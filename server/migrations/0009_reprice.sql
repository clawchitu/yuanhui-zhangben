-- 0009：改进价（H11，docs/plan-v2.md §3.3「改进价的记法」、§4.3、§5.2、§14 H11）。新 op 类型 reprice。
-- 只给 ops.type 的 CHECK 多放行一个值：不加表、不加列、不动任何一行数据（重建约束时全表校验一遍，老数据都在原来的枚举里）。
-- entries.type 不动：改进价写的流水全是已有的类型（stock_in / opening、它们的冲销行、cost_adjust、cost_fix）。
-- 回滚：不回滚迁移。代码可以回退到上一版：旧代码不按 ops.type 的枚举读数据，库里已有 type = 'reprice' 的 op 也照常跑
--（重发这些 op 走幂等，原样返回留档的结果）。真要撤掉：先确认 ops 里没有 type = 'reprice' 的行，
-- 再把 ops_type_check 改回 0008 的那一版、删 schema_migrations 里这一行。

-- 和 0008 同一个写法：按定义找（当前 schema 下 ops 表上含 type = ANY 的那一条），不写死名字，
-- 找不到或不止一条就报错、整个迁移回滚。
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
  'stock_in', 'opening', 'product_review_complete', 'count', 'expiry_dispose', 'lot_snooze', 'redeem', 'reprice'));
