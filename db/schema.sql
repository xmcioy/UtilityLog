-- ============================================================
-- UtilityLog 数据库 Schema（SQLite）
-- 版本: 0.6.0
-- 说明:
--   - 多用户（users / api_tokens / user_settings）已启用
--   - families 与 bills_* 均带 user_id，数据按用户隔离
--   - family_members 实现家庭共享：共享成员拥有与拥有者同等的管理权限
--   - 双后端：SQLite（本文件）/ MySQL（schema.mysql.sql）语义等价
-- ============================================================

PRAGMA foreign_keys = ON;

-- ------------------------------------------------------------
-- 家庭表（账单归属的家庭；归属 user_id 用户）
-- 唯一约束：UNIQUE(user_id, name) —— 家庭名在「同一用户内」唯一，
--           与 MySQL 版 uq_families_user_name 语义等价（0.3.2 修正）
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS families (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    name       TEXT NOT NULL,
    user_id    INTEGER REFERENCES users(id),
    created_at TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    UNIQUE(user_id, name)
);

-- ------------------------------------------------------------
-- 家庭成员表（家庭共享）定义见文件末尾（与 MySQL 版顺序一致）
-- ------------------------------------------------------------

-- ------------------------------------------------------------
-- 水费账单表
-- 总价 amount = water_fee(水费金额) + sewage_fee(污水处理费金额)
-- 污水费计收比例 0.9（按用水量 90% 计收）
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bills_water (
    id                INTEGER PRIMARY KEY AUTOINCREMENT,
    family_id         INTEGER NOT NULL REFERENCES families(id),
    user_id           INTEGER REFERENCES users(id),
    bill_month        TEXT NOT NULL,              -- YYYY-MM
    usage             REAL,                       -- 用量 m³
    usage_unit        TEXT DEFAULT 'm³',
    prev_reading      REAL,                       -- 上期读数
    cur_reading       REAL,                       -- 本期读数
    water_unit_price  REAL,                       -- 水费单价（元/m³）
    sewage_unit_price REAL,                       -- 污水单价（元/m³）
    water_fee         REAL,                       -- 水费金额（元）
    sewage_fee        REAL,                       -- 污水处理费金额（元）
    base_amount       REAL,                       -- 基础费（元）：第一档/未加价部分
    surcharge_amount  REAL,                       -- 阶梯加价合计（元）= Σ bill_tiers.surcharge_amount
    billing_mode      TEXT,                       -- 计费模式：flat（不分档）/ base（仅基础）/ surcharge（基础+加价）
    amount            REAL,                       -- 费用合计（元）= base_amount + surcharge_amount
    bill_date         TEXT,                       -- 账单日期 YYYY-MM-DD
    image             TEXT,                       -- 截图相对路径（site/images 下）
    note              TEXT,
    current_tier      TEXT,                       -- 当前档位
    tier_remaining    REAL,                       -- 本档剩余量
    year_usage        REAL,                       -- 年累计用量
    tier_detail       TEXT,                       -- JSON 档位明细
    created_at        TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    UNIQUE(family_id, bill_month)
);

-- ------------------------------------------------------------
-- 电费账单表（峰谷分项，四示数独立不可合并）
-- 总价 amount = peak_usage*peak_price + valley_usage*valley_price
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bills_electric (
    id                  INTEGER PRIMARY KEY AUTOINCREMENT,
    family_id           INTEGER NOT NULL REFERENCES families(id),
    user_id             INTEGER REFERENCES users(id),
    bill_month          TEXT NOT NULL,            -- YYYY-MM
    usage               REAL,                     -- 总用量 kWh
    usage_unit          TEXT DEFAULT 'kWh',
    prev_reading        REAL,
    cur_reading         REAL,
    unit_price          REAL,                     -- 综合/平均单价（元/kWh）
    peak_prev_reading   REAL,                     -- 峰上期示数
    peak_cur_reading    REAL,                     -- 峰本期示数
    valley_prev_reading REAL,                     -- 谷上期示数
    valley_cur_reading  REAL,                     -- 谷本期示数
    peak_usage          REAL,                     -- 峰电量
    peak_price          REAL,                     -- 峰单价
    valley_usage        REAL,                     -- 谷电量
    valley_price        REAL,                     -- 谷单价
    base_amount         REAL,                     -- 基础电费（元，未含阶梯加价）
    surcharge_amount    REAL,                     -- 阶梯加价合计（元）= Σ bill_tiers.surcharge_amount
    billing_mode        TEXT,                     -- 计费模式：flat / base / surcharge
    amount              REAL,                     -- 费用合计（元）= base_amount + surcharge_amount
    bill_date           TEXT,
    image               TEXT,
    note                TEXT,
    current_tier        TEXT,
    tier_remaining      REAL,
    year_usage          REAL,
    tier_detail         TEXT,
    created_at          TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    UNIQUE(family_id, bill_month)
);

-- ------------------------------------------------------------
-- 燃气费账单表
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bills_gas (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    family_id      INTEGER NOT NULL REFERENCES families(id),
    user_id        INTEGER REFERENCES users(id),
    bill_month     TEXT NOT NULL,                 -- YYYY-MM
    usage          REAL,                          -- 用量 m³
    usage_unit     TEXT DEFAULT 'm³',
    prev_reading   REAL,
    cur_reading    REAL,
    unit_price     REAL,                          -- 单价（元/m³）
    base_amount    REAL,                          -- 基础费（元，未含阶梯加价）
    surcharge_amount REAL,                        -- 阶梯加价合计（元）= Σ bill_tiers.surcharge_amount
    billing_mode   TEXT,                          -- 计费模式：flat / base / surcharge
    amount         REAL,                          -- 费用合计（元）= base_amount + surcharge_amount
    bill_date      TEXT,
    image          TEXT,
    note           TEXT,
    current_tier   TEXT,
    tier_remaining REAL,
    year_usage     REAL,
    tier_detail    TEXT,
    created_at     TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    UNIQUE(family_id, bill_month)
);

-- ------------------------------------------------------------
-- 阶梯分档明细子表（0.6.0）
--
-- 背景：阶梯计费的「二档加价」此前只能塞进 note / tier_detail 文本，
--       无法结构化统计与展示，也无法保证「加价合计 = 总额 - 基础额」。
--
-- 语义：
--   - bill_type + bill_id 定位所属账单（三张 bills 表 id 空间独立，必须带类型）
--   - tier_no：1/2/3…；tier_name：第一档 / 第二档 / 第三档
--   - usage/peak_usage/valley_usage：本档用量（水/气用 usage，电可拆峰谷）
--   - unit_price/peak_price/valley_price：本档**含加价后的执行单价**
--   - surcharge_unit：本档**加价单价**（元/单位，如 0.05）
--   - surcharge_amount：本档加价金额（元），满足金额不变式：
--         amount = base_amount + surcharge_amount
--         surcharge_amount = Σ bill_tiers.surcharge_amount
--   - amount：本档金额（基础 + 加价），供前端堆叠柱按档着色
--   - source：数据来源 bill（账单实收）/ estimate（按标准推算）
-- 约束：同一账单同档唯一，重录入时整组替换（先删后插）
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bill_tiers (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    bill_type        TEXT NOT NULL,               -- water / electric / gas
    bill_id          INTEGER NOT NULL,            -- bills_* 表 id
    tier_no          INTEGER NOT NULL,            -- 档序号 1/2/3
    tier_name        TEXT,                        -- 第一档 / 第二档 / 第三档
    usage            REAL,                        -- 本档用量
    peak_usage       REAL,                        -- 本档峰用量（电）
    valley_usage     REAL,                        -- 本档谷用量（电）
    unit_price       REAL,                        -- 本档执行单价（含加价）
    peak_price       REAL,                        -- 本档执行峰价（含加价）
    valley_price     REAL,                        -- 本档执行谷价（含加价）
    surcharge_unit   REAL,                        -- 本档加价单价
    surcharge_amount REAL,                        -- 本档加价金额（元）
    amount           REAL,                        -- 本档金额（元）
    source           TEXT DEFAULT 'bill',         -- bill / estimate
    created_at       TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    UNIQUE(bill_type, bill_id, tier_no)
);

CREATE INDEX IF NOT EXISTS idx_bill_tiers_bill ON bill_tiers(bill_type, bill_id);

-- ============================================================
-- 多用户表（0.2 起启用）
-- ============================================================

-- 用户表
CREATE TABLE IF NOT EXISTS users (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    username      TEXT NOT NULL UNIQUE,           -- 登录名
    password_hash TEXT NOT NULL,                  -- PBKDF2/argon2 哈希
    display_name  TEXT,
    created_at    TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    is_active     INTEGER NOT NULL DEFAULT 1
);

-- 用户 API Token（供 Skill / 外部程序调用）
CREATE TABLE IF NOT EXISTS api_tokens (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id    INTEGER NOT NULL REFERENCES users(id),
    token      TEXT NOT NULL UNIQUE,              -- secrets.token_urlsafe(32)
    scope      TEXT NOT NULL DEFAULT 'bill:write',-- 权限范围
    expires_at TEXT,                              -- 过期时间（NULL 永不过期）
    created_at TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    last_used  TEXT
);

-- 用户设置（模型 API / 展示偏好等）
CREATE TABLE IF NOT EXISTS user_settings (
    user_id    INTEGER PRIMARY KEY REFERENCES users(id),
    model_api_base  TEXT,                         -- 通用模型 API 地址
    model_api_key   TEXT,                         -- 模型 Token（加密存储）
    model_name      TEXT,
    theme           TEXT DEFAULT 'light',
    updated_at      TEXT
);

-- 迁移说明：0.2 已为 families 与 bills_* 增加 user_id 列（正式 DDL 见上）
-- 旧库升级请使用 db/migrations/migrate_multiuser.py（自动备份 + ALTER + 数据归属）

-- ------------------------------------------------------------
-- 家庭成员表（家庭共享）
--
-- 语义：families.user_id 是「拥有者」；本表额外记录被共享的成员。
--       共享成员拥有与拥有者**同等**的管理权限 ——
--       可查看、新增、修改、删除该家庭的账单。
--
-- role: owner（拥有者，建家庭时自动写入）/ member（被共享的成员）
-- 位置说明：放在 users 之后，与 MySQL 版保持一致。
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS family_members (
    family_id  INTEGER NOT NULL REFERENCES families(id) ON DELETE CASCADE,
    user_id    INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    role       TEXT NOT NULL DEFAULT 'member',
    created_at TEXT NOT NULL DEFAULT (datetime('now','localtime')),
    PRIMARY KEY (family_id, user_id)
);

CREATE INDEX IF NOT EXISTS idx_family_members_user ON family_members(user_id);
