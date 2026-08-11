import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";
import test from "node:test";
import { PGlite } from "@electric-sql/pglite";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const sql = (relativePath) => readFile(path.join(root, relativePath), "utf8");

async function createSupabaseCompatibleDatabase() {
  const db = new PGlite();
  await db.exec(`
    create role anon;
    create role authenticated;
    create role service_role;
    create schema auth;
    create schema storage;
    create function auth.uid() returns uuid language sql stable as
      'select ''11111111-1111-1111-1111-111111111111''::uuid';
    create function auth.jwt() returns jsonb language sql stable as
      'select ''{"aal":"aal2"}''::jsonb';
    create table storage.buckets(
      id text primary key,
      name text not null,
      public boolean not null default false,
      file_size_limit bigint,
      allowed_mime_types text[]
    );
    create table storage.objects(
      id uuid primary key default gen_random_uuid(),
      bucket_id text not null,
      name text not null,
      owner_id text,
      metadata jsonb default '{}'::jsonb,
      created_at timestamptz not null default statement_timestamp()
    );
    alter table storage.objects enable row level security;
  `);
  return db;
}

async function exerciseApplicationContract(db) {
  await db.exec(`
    insert into public.app_users(id, auth_id, name, role, admin_level, phone)
    values(
      'admin',
      '11111111-1111-1111-1111-111111111111',
      'Watan',
      'admin',
      'owner',
      '9647000000000'
    );
  `);

  const runtime = await db.query("select public.sarraf_runtime_contract() as value");
  assert.equal(runtime.rows[0]?.value?.contract_version, "13f-v1");

  const profile = await db.query("select public.sarraf_self_profile() as value");
  assert.equal(profile.rows[0]?.value?.id, "admin");
  assert.equal(profile.rows[0]?.value?.admin_level, "owner");

  await db.exec(`
    insert into public.app_users(id, auth_id, name, role, phone)
    values('customer-1', null, 'Sirwan', 'customer', '9647000000001');

    select public.sarraf_save_rates(
      '[{"id":"cny","buy_rate":7,"sell_rate":7.1},{"id":"iqd","buy_rate":1400,"sell_rate":1410}]'::jsonb,
      '[{"id":"rh-cny","cur_id":"cny","buy_rate":7,"sell_rate":7.1},{"id":"rh-iqd","cur_id":"iqd","buy_rate":1400,"sell_rate":1410}]'::jsonb,
      'rates:admin:11111111-1111-1111-1111-111111111111',
      'rates',
      'initial rates'
    );

    select public.sarraf_post_ledger_command(
      '[{"id":"led-seed-usd","type":"deposit","owner":"self","cur_id":"usd","amount":1000,"date":"2026-08-11T12:00:00Z"}]'::jsonb,
      'cash:admin:11111111-1111-1111-1111-111111111112',
      'deposit',
      'seed USD'
    );

    select public.sarraf_commit_transactions(
      '[{"id":"tx-buy-1","type":"buy","direct":false,"cp_id":"customer-1","cur_id":"cny","amount":100,"rate":0.14,"against_id":"usd","partner_id":null,"status":"completed","date":"2026-08-11T13:00:00Z"}]'::jsonb,
      '[]'::jsonb,
      null,
      'tx:admin:11111111-1111-1111-1111-111111111113',
      'buy',
      '100 CNY'
    );
  `);

  const readModel = await db.query("select public.sarraf_read_model_snapshot(30) as value");
  assert.equal(readModel.rows[0]?.value?.counts?.active_txs, 1);

  const history = await db.query("select public.sarraf_tx_history_page() as value");
  assert.equal(history.rows[0]?.value?.matched_count, 1);

  const approval = await db.query(`
    select public.sarraf_edit_transaction(
      '{"id":"tx-buy-1","type":"buy","direct":false,"cp_id":"customer-1","cur_id":"cny","amount":100,"rate":0.15,"against_id":"usd","status":"completed"}'::jsonb,
      '[]'::jsonb,
      'edit:admin:11111111-1111-1111-1111-111111111114',
      'edit',
      'change rate'
    ) as value
  `);
  assert.equal(approval.rows[0]?.value?.approval_required, true);

  const reconciliation = await db.query("select public.sarraf_reconciliation_report() as value");
  assert.equal(reconciliation.rows[0]?.value?.ok, true);

  const receiptTables = await db.query(`
    select count(*)::int as count
    from information_schema.tables
    where table_schema = 'public'
      and table_name in ('receipt_batches', 'receipts', 'receipt_intake_items')
  `);
  assert.equal(receiptTables.rows[0]?.count, 3);
}

test("fresh Supabase schema installs and serves the application contract", async () => {
  const db = await createSupabaseCompatibleDatabase();
  try {
    await db.exec(await sql("supabase_schema.sql"));
    await exerciseApplicationContract(db);
  } finally {
    await db.close();
  }
});

test("legacy v2 Supabase database upgrades without deleting existing data", async () => {
  const db = await createSupabaseCompatibleDatabase();
  try {
    await db.exec(await sql("supabase/legacy_core.sql"));
    await db.exec(`
      insert into public.app_users(id, name, role, phone)
      values('kept-user', 'Existing customer', 'customer', '9647000000999');
    `);
    await db.exec(await sql("supabase_upgrade_from_v2.sql"));

    const keptUser = await db.query(
      "select name from public.app_users where id = 'kept-user'",
    );
    assert.equal(keptUser.rows[0]?.name, "Existing customer");

    await exerciseApplicationContract(db);
  } finally {
    await db.close();
  }
});
