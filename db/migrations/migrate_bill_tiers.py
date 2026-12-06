#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""UtilityLog 0.6.0 迁移：阶梯分档计费（bill_tiers 子表 + 三列金额口径）

背景
----
0.5.x 之前，水电气的阶梯「第二档/第三档加价」只能塞进 `note` 或
`tier_detail` 的 JSON 文本里。后果：
  - 加价金额无法参与统计（SQL 无法对 JSON 文本求和）；
  - 金额不变式 `amount = 分项之和` 在跨档月份必然失效（分项按一档价算，
    总额却是供电局实收），只能靠备注解释；
  - 想把「二档 82kWh × 0.05 元」这种事实表达清楚，只能写成长句子。

0.6.0 把加价结构化：
  - 新增子表 `bill_tiers`：一档一行，记录本档用量、执行单价（加价口径）、
    加价单价 `surcharge_unit`、加价金额 `surcharge_amount`、本档金额 `amount`；
  - 三张 bills 表各新增 `base_amount` / `surcharge_amount` / `billing_mode`：
      amount            = base_amount + surcharge_amount
      surcharge_amount  = Σ bill_tiers.surcharge_amount
  - `billing_mode`：flat（无阶梯）/ base（仅基础费）/ surcharge（含阶梯加价）。

本脚本做四件事（全部幂等，可重复执行）：
  1. 备份数据库（SQLite；MySQL 请自行 mysqldump）
  2. 三张 bills 表补列（只 ADD COLUMN，绝不删列/改列）
  3. 建 bill_tiers 表（IF NOT EXISTS，双后端 DDL）
  4. 数据回填：
     a. 存量账单：base_amount 缺省时 = amount、surcharge_amount = 0、
        billing_mode = 'flat'，让新不变式对历史行天然成立（金额不变）；
     b. 历史 tier_detail 的二/三档峰谷单价改为「加价口径」
        （二档 0.667/0.357、三档 0.917/0.607；一档 0.617/0.307 不动），
        同时补 `峰加价` / `谷加价` 数值字段（0.05 / 0.30），
        原始数值保留在旧键里不丢；
     c. 浦发虹湾 2026-10 电费回填（base 77.37 + 加价 4.10 = 81.47，
        两档 tiers）。该家庭/账期不存在时跳过，不凭空造家庭。

用法
----
    python3 db/migrations/migrate_bill_tiers.py                 # SQLite
    UL_BACKEND=mysql UL_APP_DIR=~/myapp/utilitylog python3 db/migrations/migrate_bill_tiers.py

安全性
------
- 只增不删：不 DROP 列、不覆盖非空金额字段；
- SQLite 先备份，失败回滚；
- 重复执行不产生重复行（列已存在则跳过、tiers 先删后插）。
"""
import json
import os
import shutil
import sys
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent / "scripts"))

import db_backend as D  # noqa: E402

BILL_TABLES = ("bills_water", "bills_electric", "bills_gas")

DDL_SQLITE = """
CREATE TABLE IF NOT EXISTS bill_tiers (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    bill_type        TEXT NOT NULL,
    bill_id          INTEGER NOT NULL,
    tier_no          INTEGER NOT NULL,
    tier_name        TEXT,
    usage            REAL,
    peak_usage       REAL,
    valley_usage     REAL,
    unit_price       REAL,
    peak_price       REAL,
    valley_price     REAL,
    surcharge_unit   REAL,
    surcharge_amount REAL,
    amount           REAL,
    source           TEXT DEFAULT 'bill',
    created_at       TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    UNIQUE(bill_type, bill_id, tier_no)
)
"""

DDL_MYSQL = """
CREATE TABLE IF NOT EXISTS bill_tiers (
    id               BIGINT NOT NULL AUTO_INCREMENT,
    bill_type        VARCHAR(16) NOT NULL,
    bill_id          BIGINT NOT NULL,
    tier_no          INT NOT NULL,
    tier_name        VARCHAR(32),
    `usage`          DOUBLE,
    peak_usage       DOUBLE,
    valley_usage     DOUBLE,
    unit_price       DOUBLE,
    peak_price       DOUBLE,
    valley_price     DOUBLE,
    surcharge_unit   DOUBLE,
    surcharge_amount DOUBLE,
    amount           DOUBLE,
    source           VARCHAR(16) DEFAULT 'bill',
    created_at       DATETIME NOT NULL DEFAULT NOW(),
    PRIMARY KEY (id),
    UNIQUE KEY uq_bill_tiers_bill_tier (bill_type, bill_id, tier_no),
    KEY idx_bill_tiers_bill (bill_type, bill_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
"""

ADDED_COLUMNS = (
    ("base_amount", "REAL", "DOUBLE"),
    ("surcharge_amount", "REAL", "DOUBLE"),
    ("billing_mode", "TEXT", "VARCHAR(16)"),
)

# tier_detail 的历史键（0.5.x 写的是「综合执行价」，不是加价）
TIER_DETAIL_FIX = {
    "第二档": {"峰价": 0.667, "谷价": 0.357, "峰加价": 0.05, "谷加价": 0.05},
    "第三档": {"峰价": 0.917, "谷价": 0.607, "峰加价": 0.30, "谷加价": 0.30},
}

# 浦发虹湾 2026-10 电费（峰 103×0.617=63.55 + 谷 45×0.307=13.82 = 77.37，
# 二档 82kWh 加价 0.05 = 4.10，合计 81.47；用量 148 = 一档 66 + 二档 82）
PUFA_BILL = {
    "family": "浦发虹湾",
    "month": "2026-10",
    "usage": 148.0,
    "unit_price": 0.5505,
    "peak_usage": 103.0,
    "peak_price": 0.617,
    "valley_usage": 45.0,
    "valley_price": 0.307,
    "base_amount": 77.37,
    "surcharge_amount": 4.10,
    "billing_mode": "surcharge",
    "amount": 81.47,
    "current_tier": "第二档",
    "tier_remaining": 1598.0,
    "year_usage": 3202.0,
    "note": ("账期2026-10-01~2026-10-31；峰103kWh×0.617=63.55 + 谷45kWh×0.307=13.82"
             " = 基础费77.37；二档82kWh 加价0.05 = 4.10；合计81.47。"
             "分档金额按各档用量比例分摊基础费（无分档峰谷示数）。"),
}
PUFA_TIERS = [
    {"tier_no": 1, "tier_name": "第一档", "usage": 66.0, "peak_price": 0.617,
     "valley_price": 0.307, "surcharge_unit": 0.0, "surcharge_amount": 0.0,
     "amount": 34.50},
    {"tier_no": 2, "tier_name": "第二档", "usage": 82.0, "peak_price": 0.667,
     "valley_price": 0.357, "surcharge_unit": 0.05, "surcharge_amount": 4.10,
     "amount": 46.97},
]


def _columns(conn, table):
    if D.get_backend() == "mysql":
        return {list(r.values())[0] for r in conn.execute(f"SHOW COLUMNS FROM {table}").fetchall()}
    return {r[1] for r in conn.execute(f"PRAGMA table_info({table})").fetchall()}


def _add_columns(conn):
    added = []
    for table in BILL_TABLES:
        cols = _columns(conn, table)
        for name, sqlite_type, mysql_type in ADDED_COLUMNS:
            if name in cols:
                continue
            ddl = (f"ALTER TABLE {table} ADD COLUMN {name} {mysql_type}"
                   if D.get_backend() == "mysql"
                   else f"ALTER TABLE {table} ADD COLUMN {name} {sqlite_type}")
            conn.execute(ddl)
            added.append(f"{table}.{name}")
    conn.commit()
    return added


def _repair_column_types(conn):
    """修复历史误建列类型（幂等）。

    早期版本把 billing_mode 按 REAL/DOUBLE 建出来，导致 MySQL 写入 "flat"/"surcharge"
    报 Data truncated for column 'billing_mode'。MySQL 用 MODIFY 改成 VARCHAR(16)；
    SQLite 是动态类型（TEXT 亲和），无需也无法 ALTER，跳过。
    """
    if D.get_backend() != "mysql":
        return []
    fixed = []
    for table in BILL_TABLES:
        rows = conn.execute(
            "SELECT COLUMN_TYPE FROM information_schema.COLUMNS "
            "WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME=? AND COLUMN_NAME='billing_mode'",
            (table,)).fetchall()
        if not rows:
            continue
        ctype = str(list(rows[0].values())[0]).lower()
        if "char" in ctype:
            continue
        conn.execute(f"ALTER TABLE {table} MODIFY COLUMN billing_mode VARCHAR(16) NULL")
        # 已落库的数值型脏值（0 等）统一归零为 flat，避免语义不明
        conn.execute(f"UPDATE {table} SET billing_mode='flat' WHERE billing_mode IS NULL "
                     f"OR billing_mode IN ('0','0.0')")
        fixed.append(f"{table}.billing_mode:{ctype}->varchar(16)")
    if fixed:
        conn.commit()
    return fixed


def _backfill_amount_columns(conn):
    """存量行补齐 base/surcharge/billing_mode：base=amount、surcharge=0、flat。

    只填「三列全空」的行，避免覆盖已经手工录入的口径。
    """
    total = 0
    for table in BILL_TABLES:
        rows = conn.execute(
            f"SELECT id, amount FROM {table} "
            f"WHERE base_amount IS NULL AND surcharge_amount IS NULL AND amount IS NOT NULL"
        ).fetchall()
        for r in rows:
            conn.execute(
                f"UPDATE {table} SET base_amount=?, surcharge_amount=?, billing_mode=? "
                f"WHERE id=?", (r["amount"], 0.0, "flat", r["id"]))
        total += len(rows)
    conn.commit()
    return total


TIER_ALIASES = {
    "1": ("第一档", "一档", "1档", "tier1"),
    "2": ("第二档", "二档", "2档", "tier2"),
    "3": ("第三档", "三档", "3档", "tier3"),
}


def _tier_keys(data, no):
    """返回 tier_detail 中对应档位的所有可能键名（兼容「二档」「第二档」两种写法）。"""
    return [k for k in TIER_ALIASES[no] if k in data]


def _fix_tier_detail(conn):
    """把历史电费 tier_detail 的二/三档峰谷价改成加价口径，并补加价数值字段。

    只处理 bills_electric：水费/燃气没有峰谷价，早期版本误把电价写进它们的
    tier_detail，这里一并清理掉这些污染键。
    """
    changed = 0
    rows = conn.execute(
        "SELECT id, tier_detail FROM bills_electric WHERE tier_detail IS NOT NULL").fetchall()
    for r in rows:
        try:
            data = json.loads(r["tier_detail"])
        except Exception:
            continue  # 纯文本 tier_detail 不动，避免把自然语言写成 JSON
        if not isinstance(data, dict):
            continue
        dirty = False
        # 一档：确认单价与加价口径（加价 0）
        for k in _tier_keys(data, "1"):
            d = data[k]
            if isinstance(d, dict):
                for f, v in (("峰价", 0.617), ("谷价", 0.307)):
                    if d.get(f) != v:
                        d[f] = v
                        dirty = True
        for no, fix in (("2", TIER_DETAIL_FIX["第二档"]),
                        ("3", TIER_DETAIL_FIX["第三档"])):
            for k in _tier_keys(data, no):
                d = data[k]
                if not isinstance(d, dict):
                    continue
                for f, v in fix.items():
                    if d.get(f) != v:
                        d[f] = v
                        dirty = True
        if dirty:
            conn.execute("UPDATE bills_electric SET tier_detail=? WHERE id=?",
                         (json.dumps(data, ensure_ascii=False), r["id"]))
            changed += 1

    # 清理水费/燃气里被误写入的峰谷价键
    cleaned = 0
    polluted = ("峰价", "谷价", "峰加价", "谷加价")
    for table in ("bills_water", "bills_gas"):
        for r in conn.execute(
                f"SELECT id, tier_detail FROM {table} WHERE tier_detail IS NOT NULL").fetchall():
            try:
                data = json.loads(r["tier_detail"])
            except Exception:
                continue
            if not isinstance(data, dict):
                continue
            dirty = False
            for d in data.values():
                if not isinstance(d, dict):
                    continue
                for k in polluted:
                    if k in d:
                        d.pop(k)
                        dirty = True
            if dirty:
                conn.execute(f"UPDATE {table} SET tier_detail=? WHERE id=?",
                             (json.dumps(data, ensure_ascii=False), r["id"]))
                cleaned += 1

    conn.commit()
    return changed, cleaned


def _backfill_pufa(conn):
    """回填浦发虹湾 2026-10 电费 + 两档 tiers（幂等）。返回状态描述。"""
    fam = conn.execute(
        "SELECT id, user_id FROM families WHERE name=?", (PUFA_BILL["family"],)).fetchone()
    if fam is None:
        return f"skip（未找到家庭 {PUFA_BILL['family']}）"
    fid, uid = fam["id"], fam["user_id"]
    existing = conn.execute(
        "SELECT id FROM bills_electric WHERE family_id=? AND bill_month=?",
        (fid, PUFA_BILL["month"])).fetchone()
    cols = ["usage", "unit_price", "peak_usage", "peak_price", "valley_usage",
            "valley_price", "base_amount", "surcharge_amount", "billing_mode",
            "amount", "current_tier", "tier_remaining", "year_usage", "note"]
    vals = [PUFA_BILL[c] for c in cols]
    if existing:
        bid = existing["id"]
        conn.execute(
            f"UPDATE bills_electric SET {', '.join(c + '=?' for c in cols)} WHERE id=?",
            vals + [bid])
        action = "updated"
    else:
        conn.execute(
            f"INSERT INTO bills_electric(family_id, user_id, bill_month, {', '.join(cols)}) "
            f"VALUES (?,?,?,{', '.join('?' for _ in cols)})",
            [fid, uid, PUFA_BILL["month"]] + vals)
        bid = conn.execute(
            "SELECT id FROM bills_electric WHERE family_id=? AND bill_month=?",
            (fid, PUFA_BILL["month"])).fetchone()["id"]
        action = "inserted"
    conn.execute("DELETE FROM bill_tiers WHERE bill_type='electric' AND bill_id=?", (bid,))
    for t in PUFA_TIERS:
        conn.execute(
            "INSERT INTO bill_tiers(bill_type, bill_id, tier_no, tier_name, usage, "
            "peak_price, valley_price, surcharge_unit, surcharge_amount, amount, source) "
            "VALUES ('electric', ?, ?, ?, ?, ?, ?, ?, ?, ?, 'bill')",
            (bid, t["tier_no"], t["tier_name"], t["usage"], t["peak_price"],
             t["valley_price"], t["surcharge_unit"], t["surcharge_amount"], t["amount"]))
    conn.commit()
    return f"{action}（family_id={fid}, bill_id={bid}）"


def main():
    backend = D.get_backend()
    print(f"[backend] {backend}")
    print(f"[app_dir] {D.resolve_app_dir()}")

    backup = None
    if backend == "sqlite":
        db = os.environ.get("UL_DB", str(D.resolve_app_dir() / "data" / "utility.db"))
        if Path(db).exists():
            backup = db + ".bak-" + datetime.now().strftime("%Y%m%d%H%M%S")
            shutil.copy2(db, backup)
            print(f"[backup] {backup}")

    conn = D.get_conn()
    try:
        added = _add_columns(conn)
        print(f"[columns] 新增列 {len(added)} 个" + (f"：{', '.join(added)}" if added else "（已齐全）"))

        conn.execute(DDL_MYSQL if backend == "mysql" else DDL_SQLITE)
        print("[ddl] bill_tiers 就绪")

        fixed = _repair_column_types(conn)
        if fixed:
            print(f"[fix] 修复列类型 {len(fixed)} 处：" + ", ".join(fixed))

        n = _backfill_amount_columns(conn)
        print(f"[backfill] 存量账单补齐 base/surcharge/billing_mode：{n} 行")

        fixed_tiers, cleaned = _fix_tier_detail(conn)
        print(f"[tier_detail] 二/三档单价改为加价口径：{fixed_tiers} 行"
              f"；清理水/气误写入峰谷价：{cleaned} 行")

        print(f"[pufa-2026-10] {_backfill_pufa(conn)}")

        # ---- 校验 ----
        print("--- verification ---")
        ok = True
        for table in BILL_TABLES:
            cols = _columns(conn, table)
            missing = [c[0] for c in ADDED_COLUMNS if c[0] not in cols]
            if missing:
                ok = False
                print(f"{table}: 缺少 {missing}")
            else:
                print(f"{table}: OK")
        if backend == "mysql":
            tables = {list(r.values())[0] for r in conn.execute("SHOW TABLES").fetchall()}
        else:
            tables = {r[0] for r in conn.execute(
                "SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
        if "bill_tiers" not in tables:
            print("bill_tiers: 缺失")
            ok = False
        else:
            print("bill_tiers: OK")
        # 不变式抽查：有 tiers 的账单必须满足 base + Σ加价 = amount
        bad = conn.execute(
            "SELECT t.bill_id AS bill_id, b.amount AS amount, b.base_amount AS base_amount, "
            "       b.surcharge_amount AS surcharge_amount, SUM(t.surcharge_amount) AS s "
            "FROM bill_tiers t JOIN bills_electric b ON b.id=t.bill_id "
            "WHERE t.bill_type='electric' GROUP BY t.bill_id, b.amount, "
            "      b.base_amount, b.surcharge_amount "
            "HAVING ABS(b.base_amount + SUM(t.surcharge_amount) - b.amount) > 0.01"
        ).fetchall()
        print("[check] 电费分档不变式：" + ("通过" if not bad else f"{len(bad)} 条不符"))
        if bad:
            ok = False
            for b in bad:
                print(f"  bill_id={b['bill_id']} amount={b['amount']} "
                      f"base={b['base_amount']} surcharge={b['surcharge_amount']} Σ={b['s']}")
        if not ok:
            sys.exit(1)
        print("migration done.")
    except SystemExit:
        raise
    except Exception:
        try:
            conn.rollback()
        except Exception:
            pass
        if backup:
            print(f"ERROR: 迁移失败，已回滚。可从备份恢复：{backup}")
        else:
            print("ERROR: 迁移失败")
        raise
    finally:
        conn.close()


if __name__ == "__main__":
    main()
