-- ============================================================
-- UtilityLog 数据库 Schema（MySQL）
-- 版本: 0.6.0
-- 说明:
--   - 与 db/schema.sql（SQLite 版）结构一致，方言为 MySQL 8 / MariaDB 兼容
--   - 建库与授权由部署步骤完成（utilitylog 库 + 专用低权限用户），本文件仅建表
--   - family_members 实现家庭共享（共享成员权限等同拥有者）
--   - 使用方式（应用用户在 utilitylog 库上执行）:
--       mysql -h<host> -P<port> -u<user> -p utilitylog < db/schema.mysql.sql
-- ============================================================

-- ------------------------------------------------------------
-- 家庭表（账单归属的家庭；归属 user_id 用户）
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS families (
    id         BIGINT NOT NULL AUTO_INCREMENT,
    name       VARCHAR(255) NOT NULL,
    user_id    BIGINT,
    created_at DATETIME NOT NULL DEFAULT NOW(),
    PRIMARY KEY (id),
    UNIQUE KEY uq_families_user_name (user_id, name)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ------------------------------------------------------------
-- 家庭成员表（家庭共享）定义见文件末尾（需 users 表先存在，外键依赖）
-- ------------------------------------------------------------

-- ------------------------------------------------------------
-- 水费账单表
-- 总价 amount = water_fee(水费金额) + sewage_fee(污水处理费金额)
-- 污水费计收比例 0.9（按用水量 90% 计收）
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bills_water (
    id                BIGINT NOT NULL AUTO_INCREMENT,
    family_id         BIGINT NOT NULL,
    user_id           BIGINT,
    bill_month        VARCHAR(7) NOT NULL,          -- YYYY-MM
    `usage`         DOUBLE,                       -- 用量 m³
    usage_unit        VARCHAR(16) DEFAULT 'm³',
    prev_reading      DOUBLE,                       -- 上期读数
    cur_reading       DOUBLE,                       -- 本期读数
    water_unit_price  DOUBLE,                       -- 水费单价（元/m³）
    sewage_unit_price DOUBLE,                       -- 污水单价（元/m³）
    water_fee         DOUBLE,                       -- 水费金额（元）
    sewage_fee        DOUBLE,                       -- 污水处理费金额（元）
    base_amount       DOUBLE,                       -- 基础费（元）：第一档/未加价部分
    surcharge_amount  DOUBLE,                       -- 阶梯加价合计（元）= Σ bill_tiers.surcharge_amount
    billing_mode      VARCHAR(16),                  -- flat / base / surcharge
    amount            DOUBLE,                       -- 费用合计（元）= base_amount + surcharge_amount
    bill_date         VARCHAR(16),                  -- 账单日期 YYYY-MM-DD
    image             VARCHAR(512),                 -- 截图相对路径
    note              TEXT,
    current_tier      VARCHAR(32),
    tier_remaining    DOUBLE,
    year_usage        DOUBLE,
    tier_detail       TEXT,                         -- JSON 档位明细
    created_at        DATETIME NOT NULL DEFAULT NOW(),
    PRIMARY KEY (id),
    UNIQUE KEY uq_bills_water_family_month (family_id, bill_month)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ------------------------------------------------------------
-- 电费账单表（峰谷分项，四示数独立不可合并）
-- 总价 amount = peak_usage*peak_price + valley_usage*valley_price
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bills_electric (
    id                  BIGINT NOT NULL AUTO_INCREMENT,
    family_id           BIGINT NOT NULL,
    user_id             BIGINT,
    bill_month          VARCHAR(7) NOT NULL,        -- YYYY-MM
    `usage`         DOUBLE,                     -- 总用量 kWh
    usage_unit          VARCHAR(16) DEFAULT 'kWh',
    prev_reading        DOUBLE,
    cur_reading         DOUBLE,
    unit_price          DOUBLE,                     -- 综合/平均单价（元/kWh）
    peak_prev_reading   DOUBLE,
    peak_cur_reading    DOUBLE,
    valley_prev_reading DOUBLE,
    valley_cur_reading  DOUBLE,
    peak_usage          DOUBLE,
    peak_price          DOUBLE,
    valley_usage        DOUBLE,
    valley_price        DOUBLE,
    base_amount         DOUBLE,                     -- 基础电费（元，未含阶梯加价）
    surcharge_amount    DOUBLE,                     -- 阶梯加价合计（元）= Σ bill_tiers.surcharge_amount
    billing_mode        VARCHAR(16),                -- flat / base / surcharge
    amount              DOUBLE,                     -- 费用合计（元）= base_amount + surcharge_amount
    bill_date           VARCHAR(16),
    image               VARCHAR(512),
    note                TEXT,
    current_tier        VARCHAR(32),
    tier_remaining      DOUBLE,
    year_usage          DOUBLE,
    tier_detail         TEXT,
    created_at          DATETIME NOT NULL DEFAULT NOW(),
    PRIMARY KEY (id),
    UNIQUE KEY uq_bills_electric_family_month (family_id, bill_month)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ------------------------------------------------------------
-- 燃气费账单表
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bills_gas (
    id             BIGINT NOT NULL AUTO_INCREMENT,
    family_id      BIGINT NOT NULL,
    user_id        BIGINT,
    bill_month     VARCHAR(7) NOT NULL,             -- YYYY-MM
    `usage`         DOUBLE,                          -- 用量 m³
    usage_unit     VARCHAR(16) DEFAULT 'm³',
    prev_reading   DOUBLE,
    cur_reading    DOUBLE,
    unit_price     DOUBLE,                          -- 单价（元/m³）
    base_amount    DOUBLE,                          -- 基础费（元，未含阶梯加价）
    surcharge_amount DOUBLE,                        -- 阶梯加价合计（元）= Σ bill_tiers.surcharge_amount
    billing_mode   VARCHAR(16),                     -- flat / base / surcharge
    amount         DOUBLE,                          -- 费用合计（元）= base_amount + surcharge_amount
    bill_date      VARCHAR(16),
    image          VARCHAR(512),
    note           TEXT,
    current_tier   VARCHAR(32),
    tier_remaining DOUBLE,
    year_usage     DOUBLE,
    tier_detail    TEXT,
    created_at     DATETIME NOT NULL DEFAULT NOW(),
    PRIMARY KEY (id),
    UNIQUE KEY uq_bills_gas_family_month (family_id, bill_month)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ------------------------------------------------------------
-- 阶梯分档明细子表（0.6.0）
--
-- 语义同 db/schema.sql：bill_type + bill_id 定位账单，tier_no 档序号；
--   amount = base_amount + surcharge_amount
--   surcharge_amount = Σ bill_tiers.surcharge_amount
--   unit_price/peak_price/valley_price 为本档“含加价后的执行单价”，
--   surcharge_unit 为“加价单价”，两者不可混淆。
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS bill_tiers (
    id               BIGINT NOT NULL AUTO_INCREMENT,
    bill_type        VARCHAR(16) NOT NULL,          -- water / electric / gas
    bill_id          BIGINT NOT NULL,               -- bills_* 表 id
    tier_no          INT NOT NULL,                  -- 档序号 1/2/3
    tier_name        VARCHAR(32),                   -- 第一档 / 第二档 / 第三档
    `usage`          DOUBLE,                        -- 本档用量
    peak_usage       DOUBLE,                        -- 本档峰用量（电）
    valley_usage     DOUBLE,                        -- 本档谷用量（电）
    unit_price       DOUBLE,                        -- 本档执行单价（含加价）
    peak_price       DOUBLE,                        -- 本档执行峰价（含加价）
    valley_price     DOUBLE,                        -- 本档执行谷价（含加价）
    surcharge_unit   DOUBLE,                        -- 本档加价单价
    surcharge_amount DOUBLE,                        -- 本档加价金额（元）
    amount           DOUBLE,                        -- 本档金额（元）
    source           VARCHAR(16) DEFAULT 'bill',    -- bill / estimate
    created_at       DATETIME NOT NULL DEFAULT NOW(),
    PRIMARY KEY (id),
    UNIQUE KEY uq_bill_tiers_bill_tier (bill_type, bill_id, tier_no),
    KEY idx_bill_tiers_bill (bill_type, bill_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ============================================================
-- 多用户表（0.2 起启用）
-- ============================================================

-- 用户表
CREATE TABLE IF NOT EXISTS users (
    id            BIGINT NOT NULL AUTO_INCREMENT,
    username      VARCHAR(64) NOT NULL,            -- 登录名
    password_hash VARCHAR(512) NOT NULL,           -- PBKDF2 哈希
    display_name  VARCHAR(128),
    created_at    DATETIME NOT NULL DEFAULT NOW(),
    is_active     TINYINT NOT NULL DEFAULT 1,
    PRIMARY KEY (id),
    UNIQUE KEY uq_users_username (username)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- 用户 API Token
CREATE TABLE IF NOT EXISTS api_tokens (
    id         BIGINT NOT NULL AUTO_INCREMENT,
    user_id    BIGINT NOT NULL,
    token      VARCHAR(255) NOT NULL,              -- secrets.token_urlsafe(32)
    scope      VARCHAR(32) NOT NULL DEFAULT 'bill:write',
    expires_at VARCHAR(32),                        -- 过期时间（NULL 永不过期）
    created_at DATETIME NOT NULL DEFAULT NOW(),
    last_used  VARCHAR(32),
    PRIMARY KEY (id),
    UNIQUE KEY uq_api_tokens_token (token)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- 用户设置（模型 API / 展示偏好等）
CREATE TABLE IF NOT EXISTS user_settings (
    user_id        BIGINT NOT NULL PRIMARY KEY,
    model_api_base VARCHAR(512),
    model_api_key  TEXT,
    model_name     VARCHAR(128),
    theme          VARCHAR(16) DEFAULT 'light',
    updated_at     VARCHAR(32)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ------------------------------------------------------------
-- 家庭成员表（家庭共享）
--
-- 语义：families.user_id 是「拥有者」；本表额外记录被共享的成员。
--       共享成员拥有与拥有者**同等**的管理权限 ——
--       可查看、新增、修改、删除该家庭的账单。
--
-- role: owner（拥有者，建家庭时自动写入）/ member（被共享的成员）
-- 位置说明：放在 users 之后，满足外键的被引用表需先存在。
-- ------------------------------------------------------------
CREATE TABLE IF NOT EXISTS family_members (
    family_id  BIGINT NOT NULL,
    user_id    BIGINT NOT NULL,
    role       VARCHAR(16) NOT NULL DEFAULT 'member',
    created_at DATETIME NOT NULL DEFAULT NOW(),
    PRIMARY KEY (family_id, user_id),
    KEY idx_family_members_user (user_id),
    CONSTRAINT fk_fm_family FOREIGN KEY (family_id) REFERENCES families(id) ON DELETE CASCADE,
    CONSTRAINT fk_fm_user   FOREIGN KEY (user_id)   REFERENCES users(id)   ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
