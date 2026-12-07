-- 0008：换购（H10，docs/plan-v2.md §3.3、§4.3、§14 H10）。新 op 类型 redeem + 新表 redeems。
-- 换购是不带商品、不动库存和货值的一笔收入，不进 entries（entries 每行都有商品，I1–I6 和对账都按商品求和）。
-- 只加不改：现有表的行一行都不动；ops.type 的 CHECK 只是多放行一个值（重建约束时全表校验一遍，老数据都在原来的枚举里）。
-- 回滚：不回滚迁移。代码可以回退到上一版（旧代码不读这张表）；但库里已经有换购时，旧代码的注销清除 / 演示重置会被
-- redeems → ops 的外键挡住（旧的 STORE_DATA_TABLES 不删 redeems），要先手工 DELETE FROM redeems WHERE store_id = …。
-- 真要撤掉：先确认 redeems 为空且 ops 里没有 type = 'redeem' 的行，再 DROP TABLE redeems、把 ops_type_check 改回去、
-- 删 schema_migrations 里这一行。

CREATE TABLE redeems (
  -- 原行的 id 由手机生成（op 的 redeem_id）；冲销行的 id 由服务器派生（ledger/ids.ts 的 derivedId）
  id               uuid NOT NULL,
  store_id         uuid NOT NULL,
  op_id            uuid NOT NULL,
  -- 冲销行指向原行（§3.3 撤销的记法）
  reverses_id      uuid,
  -- 原行为正，冲销行取反；上限同单行金额（§5.0）
  amount_fen       bigint NOT NULL CHECK (amount_fen BETWEEN -99999999 AND 99999999),
  device_id        uuid NOT NULL,
  occurred_at      timestamptz NOT NULL,
  received_at      timestamptz NOT NULL DEFAULT now(),
  voided_at        timestamptz,
  voided_by_device uuid,
  flags            jsonb NOT NULL DEFAULT '{}'::jsonb,
  rev              bigint NOT NULL CHECK (rev >= 1),
  PRIMARY KEY (store_id, id),
  FOREIGN KEY (store_id, op_id) REFERENCES ops (store_id, id),
  FOREIGN KEY (store_id, device_id) REFERENCES devices (store_id, id),
  FOREIGN KEY (store_id, voided_by_device) REFERENCES devices (store_id, id),
  CONSTRAINT redeems_reverses_fkey FOREIGN KEY (store_id, reverses_id) REFERENCES redeems (store_id, id),
  -- 原行：金额为正、不指向别的行；冲销行：金额为负、指向原行
  CONSTRAINT redeems_sign_check CHECK (
    (reverses_id IS NULL AND amount_fen > 0) OR (reverses_id IS NOT NULL AND amount_fen < 0)),
  CONSTRAINT redeems_reverses_not_self CHECK (reverses_id IS NULL OR reverses_id <> id),
  -- 只有原行能被撤销；撤销时间和撤销设备同有同无
  CONSTRAINT redeems_voided_consistent CHECK (
    (voided_at IS NULL) = (voided_by_device IS NULL) AND (reverses_id IS NULL OR voided_at IS NULL))
);
CREATE UNIQUE INDEX redeems_store_rev_key ON redeems (store_id, rev);
-- 一行最多被冲销一次（撤销两次第二次无操作，§4.4）
CREATE UNIQUE INDEX redeems_reverses_key ON redeems (store_id, reverses_id) WHERE reverses_id IS NOT NULL;
-- 报表按上海时区的日 / 月求和
CREATE INDEX redeems_occurred_idx ON redeems (store_id, occurred_at);
CREATE INDEX redeems_op_idx ON redeems (store_id, op_id);
-- 收银员只拉本机最近 2 天的（§3.4）
CREATE INDEX redeems_device_idx ON redeems (store_id, device_id, occurred_at);

-- ops.type 的枚举加 'redeem'。0001 里是列上的匿名 CHECK，Postgres 自动起名 ops_type_check；
-- 这里按定义找（当前 schema 下 ops 表上含 type = ANY 的那一条），不写死名字，找不到或不止一条就报错、整个迁移回滚。
DO $$
DECLARE
  tbl   regclass := to_regclass(quote_ident(current_schema()) || '.ops');
  r     record;
  names text[] := '{}';
BEGIN
  -- 先按表取出这张表自己的 CHECK，再逐条看定义：不在一条 SQL 里对整个 pg_constraint 调 pg_get_constraintdef
  --（库里别的 schema 正在被删时，那样会碰到已经不存在的表而报错；并行跑的测试就是这种情况）
  FOR r IN SELECT c.oid, c.conname FROM pg_constraint c WHERE c.conrelid = tbl AND c.contype = 'c' LOOP
    IF pg_get_constraintdef(r.oid) LIKE '%type = ANY%' THEN
      names := names || r.conname::text;
    END IF;
  END LOOP;
  IF coalesce(array_length(names, 1), 0) <> 1 THEN
    RAISE EXCEPTION 'ops.type 的 CHECK 约束应该正好一条，实际：%', names;
  END IF;
  EXECUTE format('ALTER TABLE ops DROP CONSTRAINT %I', names[1]);
END $$;
ALTER TABLE ops ADD CONSTRAINT ops_type_check CHECK (type IN (
  'sale_batch', 'void', 'product_upsert', 'product_edit', 'barcode_link', 'barcode_unlink',
  'stock_in', 'opening', 'product_review_complete', 'count', 'expiry_dispose', 'lot_snooze', 'redeem'));
