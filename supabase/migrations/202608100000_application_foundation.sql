-- Fish Management application foundation.
--
-- The original repository shipped only the five legacy money tables, while the
-- frontend and the receipt migrations depend on the objects below.  This
-- migration is deliberately additive: it upgrades a database that already ran
-- the legacy supabase_schema.sql without deleting or rewriting existing rows.
begin;

-- ─────────────────────────────────────────────────────────────────────────────
-- Extend the legacy tables to the contract used by the current application.
-- ─────────────────────────────────────────────────────────────────────────────
alter table public.currencies add column if not exists external boolean not null default false;
alter table public.currencies add column if not exists buy_rate numeric(20,8);
alter table public.currencies add column if not exists sell_rate numeric(20,8);
alter table public.currencies add column if not exists rate_updated timestamptz;

alter table public.app_users add column if not exists admin_level text;
alter table public.app_users add column if not exists scope_curs text[] not null default '{}';

do $$ begin
  alter table public.app_users add constraint app_users_admin_level_check
    check (admin_level is null or admin_level in ('owner','admin')) not valid;
exception when duplicate_object then null; end $$;

create unique index if not exists sarraf_app_users_auth_phone_uq
  on public.app_users ((regexp_replace(coalesce(phone,''),'\D','','g')))
  where not deleted and phone is not null and regexp_replace(phone,'\D','','g') <> '';

alter table public.ledger add column if not exists reversal_of text references public.ledger(id);
alter table public.ledger add column if not exists command_key text;
alter table public.ledger add column if not exists created_by text references public.app_users(id);
alter table public.ledger add column if not exists approval_id text;
alter table public.ledger add column if not exists commission_rate_snapshot numeric(10,6);
alter table public.ledger add column if not exists commission_amount_snapshot numeric(20,6);
create index if not exists idx_ledger_reversal on public.ledger(reversal_of) where reversal_of is not null;
create index if not exists idx_ledger_command on public.ledger(command_key) where command_key is not null;

alter table public.txs add column if not exists direct boolean not null default false;
alter table public.txs add column if not exists pair_id text;
alter table public.txs add column if not exists direct_role text;
alter table public.txs add column if not exists own_money boolean not null default false;
alter table public.txs add column if not exists buy_rate numeric(20,8);
alter table public.txs add column if not exists buy_total numeric(20,6);
alter table public.txs add column if not exists cost_basis_usd numeric(20,6);
alter table public.txs add column if not exists partner_rate_snapshot numeric(10,6);
alter table public.txs add column if not exists partner_fee_snapshot numeric(20,6);
alter table public.txs add column if not exists version_no integer not null default 1;
alter table public.txs add column if not exists last_approval_id text;
create index if not exists idx_txs_date_id on public.txs(date desc,id);
create index if not exists idx_txs_pair on public.txs(pair_id) where pair_id is not null;

do $$ begin
  alter table public.txs add constraint txs_direct_role_check
    check (direct_role is null or direct_role in ('buy','sell')) not valid;
exception when duplicate_object then null; end $$;

-- Codes are assigned in the database so concurrent browsers cannot reuse one.
create sequence if not exists public.sarraf_tx_code_seq;
select setval(
  'public.sarraf_tx_code_seq',
  greatest(coalesce((select max(code) from public.txs),0),1),
  coalesce((select max(code) from public.txs),0) > 0
);

-- ─────────────────────────────────────────────────────────────────────────────
-- Accounts, transfers, close-day records, notifications and audit controls.
-- ─────────────────────────────────────────────────────────────────────────────
create table if not exists public.account_ledger (
  id text primary key,
  user_id text not null references public.app_users(id),
  kind text not null check (kind in ('cash','debt')),
  cur_id text not null references public.currencies(id),
  amount numeric(20,6) not null check (amount <> 0),
  type text not null,
  ref_id text,
  note text,
  created_by text references public.app_users(id),
  reversal_of text references public.account_ledger(id),
  command_key text,
  approval_id text,
  created_at timestamptz not null default statement_timestamp()
);
create index if not exists account_ledger_user_idx on public.account_ledger(user_id,cur_id,created_at);
create index if not exists account_ledger_ref_idx on public.account_ledger(ref_id) where ref_id is not null;

create table if not exists public.account_transfers (
  id text primary key,
  from_id text not null references public.app_users(id),
  from_name text,
  to_id text not null references public.app_users(id),
  to_name text,
  cur_id text not null references public.currencies(id),
  amount numeric(20,6) not null check (amount > 0),
  note text,
  created_by text references public.app_users(id),
  command_key text,
  approval_id text,
  created_at timestamptz not null default statement_timestamp(),
  check (from_id <> to_id)
);

create table if not exists public.day_closes (
  id text primary key,
  close_date date not null,
  lines jsonb not null default '[]'::jsonb check (jsonb_typeof(lines)='array'),
  total_diff numeric(20,6) not null default 0,
  has_diff boolean not null default false,
  note text,
  adjust boolean not null default false,
  closed_by text references public.app_users(id),
  command_key text,
  approval_id text,
  created_at timestamptz not null default statement_timestamp()
);
create index if not exists day_closes_date_idx on public.day_closes(close_date desc,created_at desc);

create table if not exists public.rate_history (
  id text primary key,
  cur_id text not null references public.currencies(id),
  buy_rate numeric(20,8),
  sell_rate numeric(20,8),
  changed_by text references public.app_users(id),
  created_at timestamptz not null default statement_timestamp(),
  check (buy_rate is null or buy_rate > 0),
  check (sell_rate is null or sell_rate > 0)
);
create index if not exists rate_history_cur_idx on public.rate_history(cur_id,created_at);

create table if not exists public.notes (
  id text primary key,
  user_id text references public.app_users(id),
  kind text not null default 'info',
  title text not null,
  body text,
  link text,
  ref_id text,
  seen boolean not null default false,
  created_at timestamptz not null default statement_timestamp()
);
create index if not exists notes_user_idx on public.notes(user_id,seen,created_at desc);

create table if not exists public.control_settings (
  id boolean primary key default true check (id),
  transaction_approval_usd numeric,
  cash_approval_usd numeric,
  transfer_approval_usd numeric,
  require_edit_approval boolean not null default true,
  require_void_approval boolean not null default true,
  require_unsettle_approval boolean not null default true,
  require_day_close_diff_approval boolean not null default true,
  owner_override_enabled boolean not null default true,
  approval_expiry_hours integer not null default 24 check (approval_expiry_hours between 1 and 168),
  business_timezone text not null default 'Asia/Baghdad',
  maintenance_mode boolean not null default false,
  maintenance_reason text,
  maintenance_changed_by text references public.app_users(id),
  maintenance_changed_at timestamptz,
  updated_by text references public.app_users(id),
  updated_at timestamptz not null default statement_timestamp(),
  check (transaction_approval_usd is null or transaction_approval_usd > 0),
  check (cash_approval_usd is null or cash_approval_usd > 0),
  check (transfer_approval_usd is null or transfer_approval_usd > 0)
);
insert into public.control_settings(id) values(true) on conflict(id) do nothing;

create table if not exists public.financial_commands (
  actor_id text not null references public.app_users(id),
  command_key text not null,
  operation text not null,
  result jsonb not null check (jsonb_typeof(result)='object'),
  created_at timestamptz not null default statement_timestamp(),
  primary key(actor_id,command_key)
);

create table if not exists public.approval_requests (
  id text primary key,
  request_key text not null unique,
  operation text not null,
  subject_key text,
  payload jsonb not null default '{}'::jsonb check (jsonb_typeof(payload)='object'),
  amount_usd numeric,
  reason text not null,
  status text not null default 'pending'
    check (status in ('pending','approved','executed','rejected','failed','expired','cancelled')),
  maker_auth_id uuid not null,
  maker_app_id text not null references public.app_users(id),
  maker_name text,
  checker_auth_id uuid,
  checker_app_id text references public.app_users(id),
  checker_name text,
  decision_note text,
  owner_override boolean not null default false,
  result jsonb,
  error_text text,
  created_at timestamptz not null default statement_timestamp(),
  expires_at timestamptz not null,
  decided_at timestamptz,
  executed_at timestamptz
);
create index if not exists approval_requests_status_idx on public.approval_requests(status,created_at desc);

create table if not exists public.approval_events (
  id bigint generated always as identity primary key,
  approval_id text not null references public.approval_requests(id),
  event text not null,
  actor_auth_id uuid,
  actor_app_id text references public.app_users(id),
  actor_name text,
  detail text,
  created_at timestamptz not null default statement_timestamp()
);
create index if not exists approval_events_request_idx on public.approval_events(approval_id,created_at);

create table if not exists public.tx_versions (
  id bigint generated always as identity primary key,
  tx_id text not null references public.txs(id),
  tx_code integer,
  version_no integer not null,
  action text not null,
  before_data jsonb,
  after_data jsonb,
  command_key text,
  approval_id text,
  maker_auth_id uuid,
  checker_auth_id uuid,
  actor_auth_id uuid,
  actor_app_id text references public.app_users(id),
  created_at timestamptz not null default statement_timestamp()
);
create index if not exists tx_versions_tx_idx on public.tx_versions(tx_id,version_no desc);

-- ─────────────────────────────────────────────────────────────────────────────
-- Receipt foundation required before the versioned receipt migrations run.
-- ─────────────────────────────────────────────────────────────────────────────
create table if not exists public.receipt_batches (
  id text primary key,
  customer_id text references public.app_users(id),
  customer_name text,
  partner_id text references public.app_users(id),
  direction text not null check (direction in ('in','out','buy','sell')),
  status text not null default 'new' check (status in ('new','done')),
  currency text not null,
  total_gross numeric(20,6) not null default 0,
  total_fee numeric(20,6) not null default 0,
  total_net numeric(20,6) not null default 0,
  n integer not null default 0,
  dup_n integer not null default 0,
  rejected_n integer not null default 0,
  uploaded_by text references public.app_users(id),
  source text not null default 'app',
  created_at timestamptz not null default statement_timestamp()
);
create index if not exists receipt_batches_created_idx on public.receipt_batches(created_at desc);
create index if not exists receipt_batches_customer_idx on public.receipt_batches(customer_id,created_at desc);
create index if not exists receipt_batches_partner_idx on public.receipt_batches(partner_id,created_at desc);

create table if not exists public.receipts (
  id text primary key,
  batch_id text not null references public.receipt_batches(id) on delete cascade,
  customer_id text references public.app_users(id),
  customer_name text,
  partner_id text references public.app_users(id),
  direction text not null check (direction in ('in','out','buy','sell')),
  amount numeric(20,6) not null,
  fee numeric(20,6) not null default 0,
  fee_original numeric(20,6),
  fee_discount numeric(20,6) not null default 0,
  platform text,
  net_amount numeric(20,6),
  currency text not null,
  sender text,
  receiver text,
  ref_no text,
  tx_time time,
  tx_date date,
  bank text,
  note text,
  image_hash text,
  image_path text,
  status text not null default 'ok',
  counted boolean not null default true,
  reject_code text,
  reject_reason text,
  dup_of text,
  dup_of_date timestamptz,
  dup_of_who text,
  uploaded_by text references public.app_users(id),
  raw jsonb not null default '{}'::jsonb check (jsonb_typeof(raw)='object'),
  created_at timestamptz not null default statement_timestamp(),
  check (amount >= 0),
  check (fee >= 0)
);
create index if not exists receipts_batch_idx on public.receipts(batch_id,created_at);
create index if not exists receipts_customer_idx on public.receipts(customer_id,created_at desc);
create index if not exists receipts_partner_idx on public.receipts(partner_id,created_at desc);

create table if not exists public.receipt_events (
  id bigint generated always as identity primary key,
  batch_id text not null references public.receipt_batches(id) on delete cascade,
  receipt_id text references public.receipts(id) on delete cascade,
  event_type text not null,
  actor_id text references public.app_users(id),
  detail jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default statement_timestamp()
);

-- ─────────────────────────────────────────────────────────────────────────────
-- Identity helpers.  They are SECURITY DEFINER so RLS checks do not recurse.
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.is_admin() returns boolean
language sql security definer stable
set search_path=pg_catalog,public
as $$
  select exists(
    select 1 from public.app_users
    where auth_id=auth.uid() and role='admin' and not deleted
  );
$$;

create or replace function public.my_app_id() returns text
language sql security definer stable
set search_path=pg_catalog,public
as $$
  select id from public.app_users where auth_id=auth.uid() and not deleted limit 1;
$$;

create or replace function public.my_role() returns text
language sql security definer stable
set search_path=pg_catalog,public
as $$
  select role from public.app_users where auth_id=auth.uid() and not deleted limit 1;
$$;

create or replace function public.is_owner() returns boolean
language sql security definer stable
set search_path=pg_catalog,public
as $$
  select exists(
    select 1 from public.app_users
    where auth_id=auth.uid() and role='admin' and admin_level='owner' and not deleted
  );
$$;

create or replace function public.sarraf_require_actor(
  p_admin boolean default false,
  p_owner boolean default false,
  p_allow_office boolean default false
) returns public.app_users
language plpgsql security definer stable
set search_path=pg_catalog,public,auth
as $$
declare v_actor public.app_users%rowtype; v_aal text;
begin
  select * into v_actor from public.app_users where auth_id=auth.uid() and not deleted;
  if not found then raise exception using errcode='42501',message='not authorized'; end if;
  if p_owner and not (v_actor.role='admin' and v_actor.admin_level='owner') then
    raise exception using errcode='42501',message='owner authorization required';
  end if;
  if p_admin and v_actor.role<>'admin' and not (p_allow_office and v_actor.role='office') then
    raise exception using errcode='42501',message='administrator authorization required';
  end if;
  if v_actor.role in ('admin','office') then
    v_aal:=coalesce(auth.jwt()->>'aal','aal1');
    if v_aal<>'aal2' then
      raise exception using errcode='42501',message='multi-factor authentication required';
    end if;
  end if;
  return v_actor;
end;
$$;

create or replace function public.sarraf_currency_to_usd(p_amount numeric,p_cur_id text)
returns numeric language sql stable security definer
set search_path=pg_catalog,public
as $$
  select case
    when p_amount is null then null
    when lower(p_cur_id)='usd' then p_amount
    else p_amount/nullif(coalesce(
      (select (c.buy_rate+c.sell_rate)/2 from public.currencies c
       where c.id=p_cur_id and c.buy_rate>0 and c.sell_rate>0),
      (select c.buy_rate from public.currencies c where c.id=p_cur_id and c.buy_rate>0),
      (select c.sell_rate from public.currencies c where c.id=p_cur_id and c.sell_rate>0)
    ),0)
  end;
$$;

create or replace function public.sarraf_assert_writes_open()
returns void language plpgsql security definer stable
set search_path=pg_catalog,public
as $$
begin
  if (select maintenance_mode from public.control_settings where id=true) then
    raise exception using errcode='55000',message='financial writes are frozen';
  end if;
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- RLS and base grants.  Money tables are written only by protected RPCs.
-- ─────────────────────────────────────────────────────────────────────────────
alter table public.currencies enable row level security;
alter table public.app_users enable row level security;
alter table public.ledger enable row level security;
alter table public.txs enable row level security;
alter table public.audit enable row level security;
alter table public.account_ledger enable row level security;
alter table public.account_transfers enable row level security;
alter table public.day_closes enable row level security;
alter table public.rate_history enable row level security;
alter table public.notes enable row level security;
alter table public.control_settings enable row level security;
alter table public.financial_commands enable row level security;
alter table public.approval_requests enable row level security;
alter table public.approval_events enable row level security;
alter table public.tx_versions enable row level security;
alter table public.receipt_batches enable row level security;
alter table public.receipts enable row level security;
alter table public.receipt_events enable row level security;

revoke all on public.ledger,public.txs,public.account_ledger,public.account_transfers,
  public.day_closes,public.rate_history,public.control_settings,public.financial_commands,
  public.approval_requests,public.approval_events,public.tx_versions from anon,authenticated;
grant select on public.currencies,public.app_users,public.ledger,public.txs,public.audit,
  public.account_ledger,public.account_transfers,public.day_closes,public.rate_history,
  public.notes,public.approval_requests,public.approval_events,public.tx_versions to authenticated;
grant insert,update on public.notes to authenticated;

drop policy if exists cur_read on public.currencies;
drop policy if exists cur_admin on public.currencies;
create policy cur_read on public.currencies for select to authenticated using(true);

drop policy if exists usr_admin on public.app_users;
drop policy if exists usr_self on public.app_users;
create policy usr_staff_read on public.app_users for select to authenticated
  using(public.is_admin() or public.my_role()='office');
create policy usr_self on public.app_users for select to authenticated using(auth_id=auth.uid());

drop policy if exists led_admin on public.ledger;
drop policy if exists led_partner on public.ledger;
drop policy if exists led_investor on public.ledger;
drop policy if exists led_office_ins on public.ledger;
create policy led_admin_read on public.ledger for select to authenticated using(public.is_admin());
create policy led_office_read on public.ledger for select to authenticated using(public.my_role()='office');
create policy led_partner_read on public.ledger for select to authenticated using(partner_id=public.my_app_id());
create policy led_investor_read on public.ledger for select to authenticated using(investor_id=public.my_app_id());

drop policy if exists tx_admin on public.txs;
drop policy if exists tx_customer on public.txs;
drop policy if exists tx_office_r on public.txs;
drop policy if exists tx_office_u on public.txs;
create policy tx_admin_read on public.txs for select to authenticated using(public.is_admin());
create policy tx_customer_read on public.txs for select to authenticated using(cp_id=public.my_app_id());
create policy tx_office_read on public.txs for select to authenticated using(public.my_role()='office' and type='buy');
create policy tx_partner_read on public.txs for select to authenticated using(partner_id=public.my_app_id());

drop policy if exists aud_admin on public.audit;
drop policy if exists aud_office_ins on public.audit;
create policy audit_admin_read on public.audit for select to authenticated using(public.is_admin());

create policy account_ledger_staff_read on public.account_ledger for select to authenticated
  using(public.is_admin() or public.my_role()='office');
create policy account_ledger_self_read on public.account_ledger for select to authenticated
  using(user_id=public.my_app_id());
create policy account_transfer_staff_read on public.account_transfers for select to authenticated
  using(public.is_admin() or public.my_role()='office');
create policy account_transfer_party_read on public.account_transfers for select to authenticated
  using(from_id=public.my_app_id() or to_id=public.my_app_id());
create policy day_close_staff_read on public.day_closes for select to authenticated
  using(public.is_admin() or public.my_role()='office');
create policy rate_history_read on public.rate_history for select to authenticated using(true);
create policy approval_admin_read on public.approval_requests for select to authenticated using(public.is_admin());
create policy approval_events_admin_read on public.approval_events for select to authenticated using(public.is_admin());
create policy tx_versions_admin_read on public.tx_versions for select to authenticated using(public.is_admin());
create policy notes_read on public.notes for select to authenticated
  using(user_id=public.my_app_id() or (user_id is null and public.is_admin()));
create policy notes_admin_insert on public.notes for insert to authenticated
  with check(public.is_admin() or public.my_role()='office');
create policy notes_update on public.notes for update to authenticated
  using(user_id=public.my_app_id() or public.is_admin())
  with check(user_id=public.my_app_id() or public.is_admin());

create policy receipt_batches_foundation_read on public.receipt_batches for select to authenticated
  using(public.is_admin() or public.my_role()='office' or customer_id=public.my_app_id() or partner_id=public.my_app_id());
create policy receipts_foundation_read on public.receipts for select to authenticated
  using(public.is_admin() or public.my_role()='office');
create policy receipt_events_foundation_read on public.receipt_events for select to authenticated
  using(public.is_admin() or public.my_role()='office' or exists(
    select 1 from public.receipt_batches b where b.id=receipt_events.batch_id
      and (b.customer_id=public.my_app_id() or b.partner_id=public.my_app_id())
  ));

-- Private receipt bucket.  The assurance migration adds restrictive policies
-- for committed images; these permissive policies are the required base half.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('receipts','receipts',false,10485760,array['image/jpeg','image/png','image/webp','image/heic','image/heif'])
on conflict(id) do update set public=false,file_size_limit=excluded.file_size_limit,
  allowed_mime_types=excluded.allowed_mime_types;

drop policy if exists receipt_storage_upload on storage.objects;
create policy receipt_storage_upload on storage.objects for insert to authenticated
with check(bucket_id='receipts' and owner_id=auth.uid()::text and name like 'ingest/%');
drop policy if exists receipt_storage_base_read on storage.objects;
create policy receipt_storage_base_read on storage.objects for select to authenticated using(bucket_id='receipts');
drop policy if exists receipt_storage_base_update on storage.objects;
create policy receipt_storage_base_update on storage.objects for update to authenticated
using(bucket_id='receipts') with check(bucket_id='receipts');
drop policy if exists receipt_storage_base_delete on storage.objects;
create policy receipt_storage_base_delete on storage.objects for delete to authenticated using(bucket_id='receipts');

commit;
