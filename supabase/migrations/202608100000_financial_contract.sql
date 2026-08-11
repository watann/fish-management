-- Fish Management server-authoritative financial contract (13F compatible).
-- All browser money writes pass through the SECURITY DEFINER commands here.
begin;

create or replace function public.sarraf_command_replay(p_actor text,p_command_key text)
returns jsonb language sql stable security definer
set search_path=pg_catalog,public
as $$
  select result from public.financial_commands
  where actor_id=p_actor and command_key=p_command_key;
$$;

create or replace function public.sarraf_store_command(
  p_actor text,p_command_key text,p_operation text,p_result jsonb
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
begin
  insert into public.financial_commands(actor_id,command_key,operation,result)
  values(p_actor,p_command_key,p_operation,p_result)
  on conflict(actor_id,command_key) do nothing;
  return coalesce(
    (select result from public.financial_commands where actor_id=p_actor and command_key=p_command_key),
    p_result
  );
end;
$$;

create or replace function public.sarraf_needs_approval(
  p_operation text,p_amount_usd numeric default null,p_has_diff boolean default false
) returns boolean language plpgsql stable security definer
set search_path=pg_catalog,public
as $$
declare s public.control_settings%rowtype;
begin
  select * into s from public.control_settings where id=true;
  return case
    when p_operation='edit_transaction' then s.require_edit_approval
    when p_operation='void_transaction' then s.require_void_approval
    when p_operation='unsettle_transaction' then s.require_unsettle_approval
    when p_operation='close_day' and p_has_diff then s.require_day_close_diff_approval
    when p_operation='commit_transactions' and s.transaction_approval_usd is not null
      then coalesce(p_amount_usd,0)>=s.transaction_approval_usd
    when p_operation in ('post_ledger','account_move','settle_transaction') and s.cash_approval_usd is not null
      then coalesce(p_amount_usd,0)>=s.cash_approval_usd
    when p_operation='account_transfer' and s.transfer_approval_usd is not null
      then coalesce(p_amount_usd,0)>=s.transfer_approval_usd
    else false
  end;
end;
$$;

create or replace function public.sarraf_queue_approval(
  p_actor public.app_users,p_operation text,p_subject text,p_payload jsonb,
  p_amount_usd numeric,p_reason text,p_command_key text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare v_id text; v_result jsonb; v_hours integer;
begin
  select id into v_id from public.approval_requests
  where request_key=p_actor.id||':'||p_command_key;
  if found then
    return jsonb_build_object('approval_required',true,'approval_id',v_id,'replayed',true);
  end if;
  select approval_expiry_hours into v_hours from public.control_settings where id=true;
  v_id:='apr-'||md5(p_actor.id||':'||p_command_key);
  insert into public.approval_requests(
    id,request_key,operation,subject_key,payload,amount_usd,reason,status,
    maker_auth_id,maker_app_id,maker_name,expires_at
  ) values(
    v_id,p_actor.id||':'||p_command_key,p_operation,p_subject,
    p_payload||jsonb_build_object('_command_key',p_command_key),p_amount_usd,
    left(coalesce(nullif(btrim(p_reason),''),p_operation),700),'pending',
    p_actor.auth_id,p_actor.id,p_actor.name,
    statement_timestamp()+make_interval(hours=>coalesce(v_hours,24))
  );
  insert into public.approval_events(approval_id,event,actor_auth_id,actor_app_id,actor_name,detail)
  values(v_id,'requested',p_actor.auth_id,p_actor.id,p_actor.name,left(p_reason,700));
  v_result:=jsonb_build_object('approval_required',true,'approval_id',v_id,'replayed',false);
  perform public.sarraf_store_command(p_actor.id,p_command_key,'approval:'||p_operation,v_result);
  return v_result;
end;
$$;

create or replace function public.sarraf_insert_ledger_rows(
  p_rows jsonb,p_actor text,p_command_key text,p_approval_id text default null
) returns integer language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare r jsonb; v_count integer:=0; v_amount numeric; v_partner text; v_rate numeric; v_fee numeric;
begin
  if jsonb_typeof(p_rows)<>'array' or jsonb_array_length(p_rows)>100 then
    raise exception using errcode='22023',message='invalid ledger rows';
  end if;
  for r in select value from jsonb_array_elements(p_rows) loop
    v_amount:=nullif(r->>'amount','')::numeric;
    if v_amount is null or v_amount=0 then
      raise exception using errcode='22023',message='ledger amount must not be zero';
    end if;
    if not exists(select 1 from public.currencies where id=r->>'cur_id') then
      raise exception using errcode='22023',message='invalid ledger currency';
    end if;
    v_partner:=nullif(btrim(r->>'partner_id'),'');
    if v_partner is not null and not exists(
      select 1 from public.app_users where id=v_partner and role='partner' and not deleted
    ) then raise exception using errcode='22023',message='invalid ledger partner'; end if;
    select rate into v_rate from public.app_users where id=v_partner;
    v_fee:=case when v_partner is not null and r->>'type'='partner_fee'
      then abs(v_amount) else null end;
    insert into public.ledger(
      id,type,owner,investor_id,cur_id,amount,partner_id,tx_id,note,date,
      reversal_of,command_key,created_by,approval_id,
      commission_rate_snapshot,commission_amount_snapshot
    ) values(
      coalesce(nullif(r->>'id',''),'led-'||md5(p_actor||':'||p_command_key||':'||v_count::text)),
      left(coalesce(nullif(r->>'type',''),'manual'),80),nullif(r->>'owner',''),
      nullif(r->>'investor_id',''),r->>'cur_id',v_amount,v_partner,nullif(r->>'tx_id',''),
      left(nullif(r->>'note',''),1000),coalesce(nullif(r->>'date','')::timestamptz,statement_timestamp()),
      nullif(r->>'reversal_of',''),p_command_key,p_actor,p_approval_id,v_rate,v_fee
    );
    v_count:=v_count+1;
  end loop;
  return v_count;
end;
$$;

create or replace function public.sarraf_post_tx_ledger(
  p_tx_id text,p_actor text,p_command_key text,p_approval_id text default null
) returns integer language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare t public.txs%rowtype; v_n integer:=0; v_rate numeric:=0; v_fee numeric:=0;
begin
  select * into t from public.txs where id=p_tx_id;
  if not found then raise exception using errcode='P0002',message='transaction not found'; end if;
  if t.partner_id is not null then
    select coalesce(rate,0) into v_rate from public.app_users where id=t.partner_id and not deleted;
  end if;

  if t.direct then
    if t.type='buy' then
      insert into public.ledger(id,type,cur_id,amount,tx_id,date,command_key,created_by,approval_id)
      values('led-'||md5(p_command_key||':'||t.id||':cur'),'buy',t.cur_id,t.amount,t.id,t.date,p_command_key,p_actor,p_approval_id);
      v_n:=v_n+1;
      if t.status='completed' then
        insert into public.ledger(id,type,cur_id,amount,tx_id,note,date,command_key,created_by,approval_id)
        values('led-'||md5(p_command_key||':'||t.id||':against'),'direct_buy',t.against_id,-t.total,t.id,'بە پارەی خۆم',t.date,p_command_key,p_actor,p_approval_id);
        v_n:=v_n+1;
      end if;
    else
      insert into public.ledger(id,type,cur_id,amount,tx_id,date,command_key,created_by,approval_id)
      values('led-'||md5(p_command_key||':'||t.id||':cur'),'sell',t.cur_id,-t.amount,t.id,t.date,p_command_key,p_actor,p_approval_id);
      v_n:=v_n+1;
      if t.status='completed' then
        insert into public.ledger(id,type,cur_id,amount,tx_id,note,date,command_key,created_by,approval_id)
        values('led-'||md5(p_command_key||':'||t.id||':against'),'direct_sell',t.against_id,t.total,t.id,'بۆ پارەی خۆم',t.date,p_command_key,p_actor,p_approval_id);
        v_n:=v_n+1;
      end if;
    end if;
    return v_n;
  end if;

  if t.type='buy' then
    insert into public.ledger(id,type,cur_id,amount,partner_id,tx_id,date,command_key,created_by,approval_id)
    values('led-'||md5(p_command_key||':'||t.id||':cur'),'buy',t.cur_id,t.amount,t.partner_id,t.id,t.date,p_command_key,p_actor,p_approval_id);
    v_n:=v_n+1;
    if t.partner_id is not null and v_rate>0 then
      v_fee:=round(t.amount*v_rate/100,coalesce((select dec from public.currencies where id=t.cur_id),2));
      if v_fee>0 then
        insert into public.ledger(
          id,type,cur_id,amount,partner_id,tx_id,note,date,command_key,created_by,approval_id,
          commission_rate_snapshot,commission_amount_snapshot
        ) values(
          'led-'||md5(p_command_key||':'||t.id||':fee'),'partner_fee',t.cur_id,-v_fee,t.partner_id,t.id,
          'عمولەی '||v_rate::text||'٪',t.date,p_command_key,p_actor,p_approval_id,v_rate,v_fee
        );
        v_n:=v_n+1;
      end if;
    end if;
    if t.status='completed' then
      insert into public.ledger(id,type,cur_id,amount,tx_id,date,command_key,created_by,approval_id)
      values('led-'||md5(p_command_key||':'||t.id||':against'),'buy',t.against_id,-t.total,t.id,t.date,p_command_key,p_actor,p_approval_id);
      v_n:=v_n+1;
    end if;
  else
    insert into public.ledger(id,type,cur_id,amount,partner_id,tx_id,date,command_key,created_by,approval_id)
    values('led-'||md5(p_command_key||':'||t.id||':cur'),'sell',t.cur_id,-t.amount,t.partner_id,t.id,t.date,p_command_key,p_actor,p_approval_id);
    v_n:=v_n+1;
    if t.status='completed' then
      insert into public.ledger(id,type,cur_id,amount,tx_id,date,command_key,created_by,approval_id)
      values('led-'||md5(p_command_key||':'||t.id||':against'),'sell',t.against_id,t.total,t.id,t.date,p_command_key,p_actor,p_approval_id);
      v_n:=v_n+1;
    end if;
  end if;
  update public.txs set partner_rate_snapshot=nullif(v_rate,0),partner_fee_snapshot=nullif(v_fee,0) where id=t.id;
  return v_n;
end;
$$;

create or replace function public.sarraf_apply_commit_transactions(
  p_txs jsonb,p_batch_id text,p_command_key text,p_action text,p_detail text,
  p_actor public.app_users,p_approval_id text default null
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare r jsonb; v_id text; v_code integer; v_type text; v_cur text; v_against text;
  v_amount numeric; v_rate numeric; v_total numeric; v_dec integer; v_status text;
  v_direct boolean; v_pair text; v_cost numeric; v_qty numeric; v_pool numeric; v_avg numeric;
  v_profit numeric; v_profit_cur text; v_saved jsonb:='[]'::jsonb; v_buy numeric;
begin
  if jsonb_typeof(p_txs)<>'array' or jsonb_array_length(p_txs)<1 or jsonb_array_length(p_txs)>10 then
    raise exception using errcode='22023',message='invalid transaction command';
  end if;
  for r in select value from jsonb_array_elements(p_txs) loop
    v_id:=coalesce(nullif(btrim(r->>'id'),''),'tx-'||md5(p_actor.id||':'||p_command_key||':'||jsonb_array_length(v_saved)::text));
    if exists(select 1 from public.txs where id=v_id) then raise exception using errcode='23505',message='transaction already exists'; end if;
    v_type:=r->>'type'; v_cur:=r->>'cur_id'; v_against:=r->>'against_id';
    v_amount:=nullif(r->>'amount','')::numeric; v_rate:=nullif(r->>'rate','')::numeric;
    v_status:=coalesce(nullif(r->>'status',''),'completed'); v_direct:=coalesce((r->>'direct')::boolean,false);
    v_pair:=nullif(r->>'pair_id','');
    if v_type not in ('buy','sell') or v_status not in ('completed','pending') or v_amount<=0 or v_rate<=0
      or v_cur=v_against or not exists(select 1 from public.currencies where id=v_cur)
      or not exists(select 1 from public.currencies where id=v_against) then
      raise exception using errcode='22023',message='invalid transaction values';
    end if;
    if nullif(r->>'cp_id','') is null and nullif(btrim(r->>'cp_name'),'') is null then
      raise exception using errcode='22023',message='transaction counterparty is required';
    end if;
    if nullif(r->>'cp_id','') is not null and not exists(
      select 1 from public.app_users where id=r->>'cp_id' and not deleted
    ) then raise exception using errcode='22023',message='invalid transaction counterparty'; end if;
    if nullif(r->>'partner_id','') is not null and not exists(
      select 1 from public.app_users where id=r->>'partner_id' and role='partner' and not deleted
    ) then raise exception using errcode='22023',message='invalid transaction partner'; end if;
    select dec into v_dec from public.currencies where id=v_against;
    v_total:=round(v_amount*v_rate,greatest(0,least(6,coalesce(v_dec,2))));
    if v_total<=0 then raise exception using errcode='22023',message='transaction total must be positive'; end if;
    v_cost:=null; v_profit:=null; v_profit_cur:=null;

    if not v_direct and v_type='buy' then
      v_cost:=public.sarraf_currency_to_usd(v_total,v_against);
    elsif not v_direct and v_type='sell' then
      select
        coalesce(sum(case when type='buy' then amount else -amount end),0),
        coalesce(sum(case when type='buy'
          then coalesce(cost_basis_usd,buy_total,public.sarraf_currency_to_usd(total,against_id))
          else -coalesce(cost_basis_usd,buy_total,0) end),0)
      into v_qty,v_pool from public.txs
      where cur_id=v_cur and not deleted and not direct and date<=coalesce(nullif(r->>'date','')::timestamptz,statement_timestamp());
      if v_qty>0 and v_qty+0.0000001>=v_amount then
        v_avg:=v_pool/v_qty; v_cost:=round(v_avg*v_amount,6);
        v_profit:=round(v_total-coalesce(
          case when v_against='usd' then v_cost else v_cost*coalesce(
            (select sell_rate from public.currencies where id=v_against and sell_rate>0),
            (select buy_rate from public.currencies where id=v_against and buy_rate>0)
          ) end,0
        ),greatest(0,least(6,coalesce(v_dec,2))));
        v_profit_cur:=v_against;
      end if;
    elsif v_direct and v_type='sell' then
      select total into v_buy from public.txs where pair_id=v_pair and direct and type='buy' and not deleted order by date desc limit 1;
      if v_buy is not null then v_profit:=round(v_total-v_buy,greatest(0,least(6,coalesce(v_dec,2)))); v_profit_cur:=v_against; end if;
    end if;

    v_code:=nextval('public.sarraf_tx_code_seq');
    insert into public.txs(
      id,code,type,direct,pair_id,direct_role,own_money,buy_rate,buy_total,cost_basis_usd,
      cp_id,cp_name,cur_id,amount,rate,against_id,total,partner_id,status,paid_at,
      profit,profit_cur_id,note,date,edited,deleted,version_no,last_approval_id
    ) values(
      v_id,v_code,v_type,v_direct,v_pair,nullif(r->>'direct_role',''),coalesce((r->>'own_money')::boolean,false),
      case when v_amount>0 and v_cost is not null then v_cost/v_amount else null end,v_cost,v_cost,
      nullif(r->>'cp_id',''),left(nullif(r->>'cp_name',''),160),v_cur,v_amount,v_rate,v_against,v_total,
      nullif(r->>'partner_id',''),v_status,nullif(r->>'paid_at','')::timestamptz,v_profit,v_profit_cur,
      left(nullif(r->>'note',''),1000),coalesce(nullif(r->>'date','')::timestamptz,statement_timestamp()),
      false,false,1,p_approval_id
    );
    perform public.sarraf_post_tx_ledger(v_id,p_actor.id,p_command_key,p_approval_id);
    insert into public.tx_versions(
      tx_id,tx_code,version_no,action,after_data,command_key,approval_id,
      maker_auth_id,actor_auth_id,actor_app_id
    ) select id,code,1,'created',to_jsonb(t),p_command_key,p_approval_id,
      p_actor.auth_id,p_actor.auth_id,p_actor.id from public.txs t where id=v_id;
    v_saved:=v_saved||jsonb_build_object('id',v_id,'code',v_code);
  end loop;
  insert into public.audit(id,date,action,detail)
  values('audit-'||md5(p_actor.id||':'||p_command_key),statement_timestamp(),left(p_action,120),left(p_detail,1500));
  return jsonb_build_object('ok',true,'transactions',v_saved,'approval_required',false);
end;
$$;

create or replace function public.sarraf_commit_transactions(
  p_txs jsonb,p_ledger jsonb,p_batch_id text,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; v_amount numeric; v_result jsonb; r jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  if char_length(coalesce(p_command_key,''))<12 then raise exception using errcode='22023',message='invalid command key'; end if;
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  for r in select value from jsonb_array_elements(p_txs) loop
    v_amount:=coalesce(v_amount,0)+abs(coalesce(public.sarraf_currency_to_usd((r->>'amount')::numeric,r->>'cur_id'),0));
  end loop;
  if public.sarraf_needs_approval('commit_transactions',v_amount,false) then
    return public.sarraf_queue_approval(a,'commit_transactions',p_batch_id,
      jsonb_build_object('txs',p_txs,'batch_id',p_batch_id,'action',p_action,'detail',p_detail),
      v_amount,p_detail,p_command_key);
  end if;
  v_result:=public.sarraf_apply_commit_transactions(p_txs,p_batch_id,p_command_key,p_action,p_detail,a,null);
  return public.sarraf_store_command(a.id,p_command_key,'commit_transactions',v_result);
end;
$$;

create or replace function public.sarraf_post_ledger_command(
  p_ledger jsonb,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; v_amount numeric:=0; v_result jsonb; r jsonb; v_n integer;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  for r in select value from jsonb_array_elements(p_ledger) loop
    v_amount:=greatest(v_amount,abs(coalesce(public.sarraf_currency_to_usd((r->>'amount')::numeric,r->>'cur_id'),0)));
  end loop;
  if public.sarraf_needs_approval('post_ledger',v_amount,false) then
    return public.sarraf_queue_approval(a,'post_ledger',null,
      jsonb_build_object('ledger',p_ledger,'action',p_action,'detail',p_detail),v_amount,p_detail,p_command_key);
  end if;
  v_n:=public.sarraf_insert_ledger_rows(p_ledger,a.id,p_command_key,null);
  insert into public.audit(id,date,action,detail) values('audit-'||md5(a.id||':'||p_command_key),statement_timestamp(),left(p_action,120),left(p_detail,1500));
  v_result:=jsonb_build_object('ok',true,'ledger_rows',v_n,'approval_required',false);
  return public.sarraf_store_command(a.id,p_command_key,'post_ledger',v_result);
end;
$$;

create or replace function public.sarraf_reverse_tx_ledger(
  p_tx_id text,p_actor text,p_command_key text,p_approval_id text default null
) returns integer language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare l public.ledger%rowtype; v_n integer:=0;
begin
  for l in
    select x.* from public.ledger x
    where x.tx_id=p_tx_id
      and not exists(select 1 from public.ledger r where r.reversal_of=x.id)
    order by x.date,x.id
  loop
    insert into public.ledger(
      id,type,owner,investor_id,cur_id,amount,partner_id,tx_id,note,date,
      reversal_of,command_key,created_by,approval_id,
      commission_rate_snapshot,commission_amount_snapshot
    ) values(
      'led-rev-'||md5(p_command_key||':'||l.id),'reversal',l.owner,l.investor_id,l.cur_id,-l.amount,
      l.partner_id,l.tx_id,'هەڵوەشاندنەوەی '||l.type,statement_timestamp(),l.id,p_command_key,p_actor,
      p_approval_id,l.commission_rate_snapshot,l.commission_amount_snapshot
    );
    v_n:=v_n+1;
  end loop;
  return v_n;
end;
$$;

create or replace function public.sarraf_apply_edit_transaction(
  p_tx jsonb,p_command_key text,p_action text,p_detail text,
  p_actor public.app_users,p_approval_id text default null
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare t public.txs%rowtype; v_before jsonb; v_dec integer; v_total numeric; v_version integer;
begin
  select * into t from public.txs where id=p_tx->>'id' for update;
  if not found then raise exception using errcode='P0002',message='transaction not found'; end if;
  if t.deleted then raise exception using errcode='22023',message='voided transaction cannot be edited'; end if;
  if t.paid_at is not null then raise exception using errcode='22023',message='unsettle the transaction before editing'; end if;
  v_before:=to_jsonb(t); perform public.sarraf_reverse_tx_ledger(t.id,p_actor.id,p_command_key,p_approval_id);
  select dec into v_dec from public.currencies where id=p_tx->>'against_id';
  v_total:=round((p_tx->>'amount')::numeric*(p_tx->>'rate')::numeric,greatest(0,least(6,coalesce(v_dec,2))));
  if (p_tx->>'amount')::numeric<=0 or (p_tx->>'rate')::numeric<=0 or v_total<=0 then
    raise exception using errcode='22023',message='invalid edited transaction values';
  end if;
  v_version:=t.version_no+1;
  update public.txs set
    type=p_tx->>'type',direct=coalesce((p_tx->>'direct')::boolean,false),pair_id=nullif(p_tx->>'pair_id',''),
    direct_role=nullif(p_tx->>'direct_role',''),own_money=coalesce((p_tx->>'own_money')::boolean,false),
    cp_id=nullif(p_tx->>'cp_id',''),cp_name=left(nullif(p_tx->>'cp_name',''),160),cur_id=p_tx->>'cur_id',
    amount=(p_tx->>'amount')::numeric,rate=(p_tx->>'rate')::numeric,against_id=p_tx->>'against_id',total=v_total,
    partner_id=nullif(p_tx->>'partner_id',''),status=coalesce(nullif(p_tx->>'status',''),'completed'),
    buy_rate=nullif(p_tx->>'buy_rate','')::numeric,buy_total=nullif(p_tx->>'buy_total','')::numeric,
    cost_basis_usd=coalesce(nullif(p_tx->>'cost_basis_usd','')::numeric,nullif(p_tx->>'buy_total','')::numeric),
    profit=nullif(p_tx->>'profit','')::numeric,profit_cur_id=nullif(p_tx->>'profit_cur_id',''),
    note=left(nullif(p_tx->>'note',''),1000),edited=true,version_no=v_version,last_approval_id=p_approval_id
  where id=t.id;
  perform public.sarraf_post_tx_ledger(t.id,p_actor.id,p_command_key,p_approval_id);
  insert into public.tx_versions(
    tx_id,tx_code,version_no,action,before_data,after_data,command_key,approval_id,
    maker_auth_id,actor_auth_id,actor_app_id
  ) select id,code,v_version,'edited',v_before,to_jsonb(x),p_command_key,p_approval_id,
      p_actor.auth_id,p_actor.auth_id,p_actor.id from public.txs x where id=t.id;
  insert into public.audit(id,date,action,detail)
  values('audit-'||md5(p_actor.id||':'||p_command_key),statement_timestamp(),left(p_action,120),left(p_detail,1500));
  return jsonb_build_object('ok',true,'transaction',(select to_jsonb(x) from public.txs x where id=t.id),'approval_required',false);
end;
$$;

create or replace function public.sarraf_edit_transaction(
  p_tx jsonb,p_ledger jsonb,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  if public.sarraf_needs_approval('edit_transaction',null,false) then
    return public.sarraf_queue_approval(a,'edit_transaction',p_tx->>'id',
      jsonb_build_object('tx',p_tx,'action',p_action,'detail',p_detail),null,p_detail,p_command_key);
  end if;
  v_result:=public.sarraf_apply_edit_transaction(p_tx,p_command_key,p_action,p_detail,a,null);
  return public.sarraf_store_command(a.id,p_command_key,'edit_transaction',v_result);
end;
$$;

create or replace function public.sarraf_apply_void_transaction(
  p_tx_id text,p_command_key text,p_action text,p_detail text,
  p_actor public.app_users,p_approval_id text default null
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare t public.txs%rowtype; v_before jsonb; v_version integer;
begin
  select * into t from public.txs where id=p_tx_id for update;
  if not found then raise exception using errcode='P0002',message='transaction not found'; end if;
  if t.deleted then return jsonb_build_object('ok',true,'transaction_id',p_tx_id,'already_voided',true); end if;
  v_before:=to_jsonb(t); perform public.sarraf_reverse_tx_ledger(t.id,p_actor.id,p_command_key,p_approval_id);
  v_version:=t.version_no+1;
  update public.txs set deleted=true,edited=true,version_no=v_version,last_approval_id=p_approval_id where id=t.id;
  insert into public.tx_versions(
    tx_id,tx_code,version_no,action,before_data,after_data,command_key,approval_id,
    maker_auth_id,actor_auth_id,actor_app_id
  ) select id,code,v_version,'voided',v_before,to_jsonb(x),p_command_key,p_approval_id,
      p_actor.auth_id,p_actor.auth_id,p_actor.id from public.txs x where id=t.id;
  insert into public.audit(id,date,action,detail)
  values('audit-'||md5(p_actor.id||':'||p_command_key),statement_timestamp(),left(p_action,120),left(p_detail,1500));
  return jsonb_build_object('ok',true,'transaction_id',p_tx_id,'approval_required',false);
end;
$$;

create or replace function public.sarraf_void_transaction(
  p_tx_id text,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  if public.sarraf_needs_approval('void_transaction',null,false) then
    return public.sarraf_queue_approval(a,'void_transaction',p_tx_id,
      jsonb_build_object('tx_id',p_tx_id,'action',p_action,'detail',p_detail),null,p_detail,p_command_key);
  end if;
  v_result:=public.sarraf_apply_void_transaction(p_tx_id,p_command_key,p_action,p_detail,a,null);
  return public.sarraf_store_command(a.id,p_command_key,'void_transaction',v_result);
end;
$$;

create or replace function public.sarraf_apply_settlement(
  p_tx_id text,p_by_office boolean,p_settle boolean,p_command_key text,p_action text,p_detail text,
  p_actor public.app_users,p_approval_id text default null
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare t public.txs%rowtype; v_version integer; v_before jsonb;
begin
  select * into t from public.txs where id=p_tx_id for update;
  if not found or t.deleted then raise exception using errcode='P0002',message='transaction not found'; end if;
  v_before:=to_jsonb(t);
  if p_settle then
    if t.status='completed' then return jsonb_build_object('ok',true,'transaction_id',t.id,'already_settled',true); end if;
    insert into public.ledger(id,type,cur_id,amount,tx_id,note,date,command_key,created_by,approval_id)
    values(
      'led-'||md5(p_command_key||':'||t.id||':settle'),
      case when t.type='buy' then 'settlement_buy' else 'settlement_sell' end,
      t.against_id,case when t.type='buy' then -t.total else t.total end,t.id,
      case when p_by_office then 'پارەدانی نووسینگە' else 'تسویەی مامەڵە' end,
      statement_timestamp(),p_command_key,p_actor.id,p_approval_id
    );
    update public.txs set status='completed',paid_at=statement_timestamp(),edited=true,
      version_no=version_no+1,last_approval_id=p_approval_id where id=t.id returning version_no into v_version;
  else
    if t.status='pending' then return jsonb_build_object('ok',true,'transaction_id',t.id,'already_pending',true); end if;
    perform public.sarraf_reverse_tx_ledger(t.id,p_actor.id,p_command_key,p_approval_id);
    update public.txs set status='pending',paid_at=null,edited=true,
      version_no=version_no+1,last_approval_id=p_approval_id where id=t.id returning version_no into v_version;
    -- Re-post the pending-side movement (and its frozen partner fee, when any).
    perform public.sarraf_post_tx_ledger(t.id,p_actor.id,p_command_key,p_approval_id);
  end if;
  insert into public.tx_versions(
    tx_id,tx_code,version_no,action,before_data,after_data,command_key,approval_id,
    maker_auth_id,actor_auth_id,actor_app_id
  ) select id,code,v_version,case when p_settle then 'settled' else 'unsettled' end,
      v_before,to_jsonb(x),p_command_key,p_approval_id,p_actor.auth_id,p_actor.auth_id,p_actor.id
    from public.txs x where id=t.id;
  insert into public.audit(id,date,action,detail)
  values('audit-'||md5(p_actor.id||':'||p_command_key),statement_timestamp(),left(p_action,120),left(p_detail,1500));
  return jsonb_build_object('ok',true,'transaction_id',t.id,'approval_required',false);
end;
$$;

create or replace function public.sarraf_settle_transaction(
  p_tx_id text,p_by_office boolean,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; t public.txs%rowtype; v_prev jsonb; v_amount numeric; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,true); perform public.sarraf_assert_writes_open();
  select * into t from public.txs where id=p_tx_id;
  if a.role='office' and (not p_by_office or t.type<>'buy') then raise exception using errcode='42501',message='office settlement is not authorized'; end if;
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  v_amount:=abs(coalesce(public.sarraf_currency_to_usd(t.total,t.against_id),0));
  if public.sarraf_needs_approval('settle_transaction',v_amount,false) then
    return public.sarraf_queue_approval(a,'settle_transaction',p_tx_id,
      jsonb_build_object('tx_id',p_tx_id,'by_office',p_by_office,'action',p_action,'detail',p_detail),v_amount,p_detail,p_command_key);
  end if;
  v_result:=public.sarraf_apply_settlement(p_tx_id,p_by_office,true,p_command_key,p_action,p_detail,a,null);
  return public.sarraf_store_command(a.id,p_command_key,'settle_transaction',v_result);
end;
$$;

create or replace function public.sarraf_unsettle_transaction(
  p_tx_id text,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  if public.sarraf_needs_approval('unsettle_transaction',null,false) then
    return public.sarraf_queue_approval(a,'unsettle_transaction',p_tx_id,
      jsonb_build_object('tx_id',p_tx_id,'action',p_action,'detail',p_detail),null,p_detail,p_command_key);
  end if;
  v_result:=public.sarraf_apply_settlement(p_tx_id,false,false,p_command_key,p_action,p_detail,a,null);
  return public.sarraf_store_command(a.id,p_command_key,'unsettle_transaction',v_result);
end;
$$;

create or replace function public.sarraf_apply_account_move(
  p_row jsonb,p_command_key text,p_action text,p_detail text,
  p_actor public.app_users,p_approval_id text default null
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare u public.app_users%rowtype; v_amount numeric; v_id text; v_type text;
begin
  select * into u from public.app_users where id=p_row->>'user_id' and not deleted;
  if not found then raise exception using errcode='22023',message='invalid account user'; end if;
  v_amount:=(p_row->>'amount')::numeric;
  if v_amount=0 or not exists(select 1 from public.currencies where id=p_row->>'cur_id') then
    raise exception using errcode='22023',message='invalid account movement';
  end if;
  v_id:=coalesce(nullif(p_row->>'id',''),'acct-'||md5(p_actor.id||':'||p_command_key));
  insert into public.account_ledger(
    id,user_id,kind,cur_id,amount,type,ref_id,note,created_by,command_key,approval_id
  ) values(
    v_id,u.id,coalesce(nullif(p_row->>'kind',''),'cash'),p_row->>'cur_id',v_amount,
    coalesce(nullif(p_row->>'type',''),case when v_amount>0 then 'deposit' else 'withdraw' end),
    nullif(p_row->>'ref_id',''),left(nullif(p_row->>'note',''),1000),p_actor.id,p_command_key,p_approval_id
  );
  v_type:=case when u.role='investor' then case when v_amount>0 then 'deposit' else 'withdraw' end
    else case when v_amount>0 then 'acc_in' else 'acc_out' end end;
  insert into public.ledger(
    id,type,owner,investor_id,cur_id,amount,note,date,command_key,created_by,approval_id
  ) values(
    'led-'||md5(p_command_key||':'||v_id),v_type,
    case when u.role='investor' then 'investor' else null end,
    case when u.role='investor' then u.id else null end,
    p_row->>'cur_id',v_amount,left(nullif(p_row->>'note',''),1000),statement_timestamp(),
    p_command_key,p_actor.id,p_approval_id
  );
  insert into public.audit(id,date,action,detail)
  values('audit-'||md5(p_actor.id||':'||p_command_key),statement_timestamp(),left(p_action,120),left(p_detail,1500));
  return jsonb_build_object('ok',true,'account_row_id',v_id,'approval_required',false);
end;
$$;

create or replace function public.sarraf_account_move(
  p_account_row jsonb,p_ledger jsonb,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; v_amount numeric; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  v_amount:=abs(coalesce(public.sarraf_currency_to_usd((p_account_row->>'amount')::numeric,p_account_row->>'cur_id'),0));
  if public.sarraf_needs_approval('account_move',v_amount,false) then
    return public.sarraf_queue_approval(a,'account_move',p_account_row->>'user_id',
      jsonb_build_object('account_row',p_account_row,'action',p_action,'detail',p_detail),v_amount,p_detail,p_command_key);
  end if;
  v_result:=public.sarraf_apply_account_move(p_account_row,p_command_key,p_action,p_detail,a,null);
  return public.sarraf_store_command(a.id,p_command_key,'account_move',v_result);
end;
$$;

create or replace function public.sarraf_apply_account_transfer(
  p_transfer jsonb,p_command_key text,p_action text,p_detail text,
  p_actor public.app_users,p_approval_id text default null
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare v_id text; v_from text; v_to text; v_cur text; v_amount numeric; v_from_name text; v_to_name text;
begin
  v_id:=coalesce(nullif(p_transfer->>'id',''),'atr-'||md5(p_actor.id||':'||p_command_key));
  v_from:=p_transfer->>'from_id'; v_to:=p_transfer->>'to_id'; v_cur:=p_transfer->>'cur_id';
  v_amount:=(p_transfer->>'amount')::numeric;
  if v_from=v_to or v_amount<=0 or not exists(select 1 from public.currencies where id=v_cur)
    or not exists(select 1 from public.app_users where id=v_from and not deleted)
    or not exists(select 1 from public.app_users where id=v_to and not deleted) then
    raise exception using errcode='22023',message='invalid account transfer';
  end if;
  if coalesce((select sum(amount) from public.account_ledger where user_id=v_from and kind='cash' and cur_id=v_cur),0)<v_amount then
    raise exception using errcode='23514',message='source account balance is insufficient';
  end if;
  select name into v_from_name from public.app_users where id=v_from;
  select name into v_to_name from public.app_users where id=v_to;
  insert into public.account_transfers(
    id,from_id,from_name,to_id,to_name,cur_id,amount,note,created_by,command_key,approval_id
  ) values(
    v_id,v_from,coalesce(nullif(p_transfer->>'from_name',''),v_from_name),v_to,
    coalesce(nullif(p_transfer->>'to_name',''),v_to_name),v_cur,v_amount,
    left(nullif(p_transfer->>'note',''),1000),p_actor.id,p_command_key,p_approval_id
  );
  insert into public.account_ledger(
    id,user_id,kind,cur_id,amount,type,ref_id,note,created_by,command_key,approval_id
  ) values
    ('acct-'||md5(p_command_key||':from'),v_from,'cash',v_cur,-v_amount,'transfer_out',v_id,
      'بۆ '||v_to_name,p_actor.id,p_command_key,p_approval_id),
    ('acct-'||md5(p_command_key||':to'),v_to,'cash',v_cur,v_amount,'transfer_in',v_id,
      'لە '||v_from_name,p_actor.id,p_command_key,p_approval_id);
  insert into public.audit(id,date,action,detail)
  values('audit-'||md5(p_actor.id||':'||p_command_key),statement_timestamp(),left(p_action,120),left(p_detail,1500));
  return jsonb_build_object('ok',true,'transfer_id',v_id,'approval_required',false);
end;
$$;

create or replace function public.sarraf_account_transfer(
  p_account_rows jsonb,p_transfer jsonb,p_ledger jsonb,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; v_amount numeric; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  v_amount:=abs(coalesce(public.sarraf_currency_to_usd((p_transfer->>'amount')::numeric,p_transfer->>'cur_id'),0));
  if public.sarraf_needs_approval('account_transfer',v_amount,false) then
    return public.sarraf_queue_approval(a,'account_transfer',p_transfer->>'id',
      jsonb_build_object('transfer',p_transfer,'action',p_action,'detail',p_detail),v_amount,p_detail,p_command_key);
  end if;
  v_result:=public.sarraf_apply_account_transfer(p_transfer,p_command_key,p_action,p_detail,a,null);
  return public.sarraf_store_command(a.id,p_command_key,'account_transfer',v_result);
end;
$$;

create or replace function public.sarraf_apply_close_day(
  p_close jsonb,p_command_key text,p_action text,p_detail text,
  p_actor public.app_users,p_approval_id text default null
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare v_id text; v_lines jsonb; r jsonb; v_amount numeric; v_cur text;
begin
  v_id:=coalesce(nullif(p_close->>'id',''),'close-'||md5(p_actor.id||':'||p_command_key));
  v_lines:=coalesce(p_close->'lines','[]'::jsonb);
  if jsonb_typeof(v_lines)<>'array' then raise exception using errcode='22023',message='invalid close-day lines'; end if;
  insert into public.day_closes(
    id,close_date,lines,total_diff,has_diff,note,adjust,closed_by,command_key,approval_id
  ) values(
    v_id,coalesce(nullif(p_close->>'close_date','')::date,current_date),v_lines,
    coalesce((p_close->>'total_diff')::numeric,0),coalesce((p_close->>'has_diff')::boolean,false),
    left(nullif(p_close->>'note',''),1000),coalesce((p_close->>'adjust')::boolean,false),
    p_actor.id,p_command_key,p_approval_id
  );
  if coalesce((p_close->>'adjust')::boolean,false) then
    for r in select value from jsonb_array_elements(v_lines) loop
      v_cur:=r->>'cur'; v_amount:=coalesce((r->>'diff')::numeric,0);
      if v_amount<>0 then
        insert into public.ledger(id,type,cur_id,amount,note,date,command_key,created_by,approval_id)
        values('led-'||md5(p_command_key||':'||v_cur),'adjustment',v_cur,v_amount,
          'ڕاستکردنەوەی بەستنی ڕۆژ',statement_timestamp(),p_command_key,p_actor.id,p_approval_id);
      end if;
    end loop;
  end if;
  insert into public.audit(id,date,action,detail)
  values('audit-'||md5(p_actor.id||':'||p_command_key),statement_timestamp(),left(p_action,120),left(p_detail,1500));
  return jsonb_build_object('ok',true,'close_id',v_id,'approval_required',false);
end;
$$;

create or replace function public.sarraf_close_day(
  p_close jsonb,p_ledger jsonb,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; v_result jsonb; v_diff boolean; v_amount numeric;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  v_diff:=coalesce((p_close->>'has_diff')::boolean,false); v_amount:=abs(coalesce((p_close->>'total_diff')::numeric,0));
  if public.sarraf_needs_approval('close_day',v_amount,v_diff) then
    return public.sarraf_queue_approval(a,'close_day',p_close->>'id',
      jsonb_build_object('close',p_close,'action',p_action,'detail',p_detail),v_amount,p_detail,p_command_key);
  end if;
  v_result:=public.sarraf_apply_close_day(p_close,p_command_key,p_action,p_detail,a,null);
  return public.sarraf_store_command(a.id,p_command_key,'close_day',v_result);
end;
$$;

create or replace function public.sarraf_save_rates(
  p_rows jsonb,p_history jsonb,p_command_key text,p_action text,p_detail text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; r jsonb; v_n integer:=0; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  if jsonb_typeof(p_rows)<>'array' then raise exception using errcode='22023',message='invalid rate rows'; end if;
  for r in select value from jsonb_array_elements(p_rows) loop
    if nullif(r->>'buy_rate','')::numeric<=0 or nullif(r->>'sell_rate','')::numeric<=0 then
      raise exception using errcode='22023',message='rates must be positive';
    end if;
    update public.currencies set buy_rate=nullif(r->>'buy_rate','')::numeric,
      sell_rate=nullif(r->>'sell_rate','')::numeric,rate_updated=statement_timestamp()
    where id=r->>'id';
    if not found then raise exception using errcode='22023',message='rate currency not found'; end if;
    v_n:=v_n+1;
  end loop;
  if jsonb_typeof(p_history)='array' then
    for r in select value from jsonb_array_elements(p_history) loop
      insert into public.rate_history(id,cur_id,buy_rate,sell_rate,changed_by)
      values(coalesce(nullif(r->>'id',''),'rate-'||md5(p_command_key||':'||v_n::text)),r->>'cur_id',
        nullif(r->>'buy_rate','')::numeric,nullif(r->>'sell_rate','')::numeric,a.id);
    end loop;
  end if;
  insert into public.audit(id,date,action,detail)
  values('audit-'||md5(a.id||':'||p_command_key),statement_timestamp(),left(p_action,120),left(p_detail,1500));
  v_result:=jsonb_build_object('ok',true,'updated',v_n);
  return public.sarraf_store_command(a.id,p_command_key,'save_rates',v_result);
end;
$$;

create or replace function public.sarraf_add_currency(p_row jsonb,p_command_key text)
returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_prev jsonb; v_id text; v_code text; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,true,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended(a.id||':'||p_command_key,0));
  v_prev:=public.sarraf_command_replay(a.id,p_command_key); if v_prev is not null then return v_prev||jsonb_build_object('replayed',true); end if;
  v_id:=lower(btrim(p_row->>'id')); v_code:=upper(btrim(p_row->>'code'));
  if v_id!~'^[a-z0-9_]{2,12}$' or v_code!~'^[A-Z0-9]{2,8}$' or char_length(btrim(p_row->>'name'))<2 then
    raise exception using errcode='22023',message='invalid currency';
  end if;
  insert into public.currencies(id,code,name,symbol,dec,external)
  values(v_id,v_code,left(btrim(p_row->>'name'),120),left(p_row->>'symbol',12),
    greatest(0,least(6,coalesce((p_row->>'dec')::integer,2))),coalesce((p_row->>'external')::boolean,false));
  v_result:=jsonb_build_object('ok',true,'currency_id',v_id);
  return public.sarraf_store_command(a.id,p_command_key,'add_currency',v_result);
end;
$$;

create or replace function public.sarraf_execute_approval(
  p_request public.approval_requests,p_checker public.app_users,p_override boolean default false
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare maker public.app_users%rowtype; p jsonb:=p_request.payload; k text; v_result jsonb;
begin
  select * into maker from public.app_users where id=p_request.maker_app_id;
  if not found then raise exception using errcode='P0002',message='approval maker no longer exists'; end if;
  k:=coalesce(p->>'_command_key','approval:'||p_request.id);
  case p_request.operation
    when 'commit_transactions' then
      v_result:=public.sarraf_apply_commit_transactions(
        p->'txs',p->>'batch_id',k,p->>'action',p->>'detail',maker,p_request.id);
    when 'edit_transaction' then
      v_result:=public.sarraf_apply_edit_transaction(
        p->'tx',k,p->>'action',p->>'detail',maker,p_request.id);
    when 'void_transaction' then
      v_result:=public.sarraf_apply_void_transaction(
        p->>'tx_id',k,p->>'action',p->>'detail',maker,p_request.id);
    when 'settle_transaction' then
      v_result:=public.sarraf_apply_settlement(
        p->>'tx_id',coalesce((p->>'by_office')::boolean,false),true,k,p->>'action',p->>'detail',maker,p_request.id);
    when 'unsettle_transaction' then
      v_result:=public.sarraf_apply_settlement(
        p->>'tx_id',false,false,k,p->>'action',p->>'detail',maker,p_request.id);
    when 'post_ledger' then
      perform public.sarraf_insert_ledger_rows(p->'ledger',maker.id,k,p_request.id);
      insert into public.audit(id,date,action,detail)
      values('audit-'||md5(maker.id||':'||k),statement_timestamp(),left(p->>'action',120),left(p->>'detail',1500));
      v_result:=jsonb_build_object('ok',true,'approval_required',false);
    when 'account_move' then
      v_result:=public.sarraf_apply_account_move(p->'account_row',k,p->>'action',p->>'detail',maker,p_request.id);
    when 'account_transfer' then
      v_result:=public.sarraf_apply_account_transfer(p->'transfer',k,p->>'action',p->>'detail',maker,p_request.id);
    when 'close_day' then
      v_result:=public.sarraf_apply_close_day(p->'close',k,p->>'action',p->>'detail',maker,p_request.id);
    else
      raise exception using errcode='22023',message='unsupported approval operation';
  end case;
  update public.financial_commands set operation=p_request.operation,result=v_result
  where actor_id=maker.id and command_key=k;
  update public.tx_versions set checker_auth_id=p_checker.auth_id
  where approval_id=p_request.id and checker_auth_id is null;
  return v_result;
end;
$$;

create or replace function public.sarraf_approve_request(
  p_approval_id text,p_command_key text,p_note text default null
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; q public.approval_requests%rowtype; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false); perform public.sarraf_assert_writes_open();
  perform pg_advisory_xact_lock(hashtextextended('approval:'||p_approval_id,0));
  select * into q from public.approval_requests where id=p_approval_id for update;
  if not found then raise exception using errcode='P0002',message='approval request not found'; end if;
  if q.status='executed' then return coalesce(q.result,'{}'::jsonb)||jsonb_build_object('replayed',true); end if;
  if q.status<>'pending' then raise exception using errcode='22023',message='approval request is not pending'; end if;
  if q.expires_at<=statement_timestamp() then
    update public.approval_requests set status='expired',decided_at=statement_timestamp() where id=q.id;
    raise exception using errcode='22023',message='approval request expired';
  end if;
  if q.maker_auth_id=a.auth_id then raise exception using errcode='42501',message='maker cannot approve own request'; end if;
  begin
    v_result:=public.sarraf_execute_approval(q,a,false);
    update public.approval_requests set status='executed',checker_auth_id=a.auth_id,checker_app_id=a.id,
      checker_name=a.name,decision_note=left(p_note,700),result=v_result,decided_at=statement_timestamp(),
      executed_at=statement_timestamp() where id=q.id;
    insert into public.approval_events(approval_id,event,actor_auth_id,actor_app_id,actor_name,detail)
    values(q.id,'approved_and_executed',a.auth_id,a.id,a.name,left(p_note,700));
  exception when others then
    update public.approval_requests set status='failed',checker_auth_id=a.auth_id,checker_app_id=a.id,
      checker_name=a.name,error_text=left(sqlerrm,1500),decided_at=statement_timestamp() where id=q.id;
    insert into public.approval_events(approval_id,event,actor_auth_id,actor_app_id,actor_name,detail)
    values(q.id,'execution_failed',a.auth_id,a.id,a.name,left(sqlerrm,700));
    raise;
  end;
  return v_result;
end;
$$;

create or replace function public.sarraf_reject_request(
  p_approval_id text,p_command_key text,p_note text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; q public.approval_requests%rowtype; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false);
  if char_length(btrim(coalesce(p_note,'')))<3 then raise exception using errcode='22023',message='rejection reason required'; end if;
  select * into q from public.approval_requests where id=p_approval_id for update;
  if not found or q.status<>'pending' then raise exception using errcode='22023',message='approval request is not pending'; end if;
  if q.maker_auth_id=a.auth_id then raise exception using errcode='42501',message='maker cannot reject own request'; end if;
  v_result:=jsonb_build_object('ok',true,'approval_id',q.id,'status','rejected');
  update public.approval_requests set status='rejected',checker_auth_id=a.auth_id,checker_app_id=a.id,
    checker_name=a.name,decision_note=left(p_note,700),result=v_result,decided_at=statement_timestamp() where id=q.id;
  insert into public.approval_events(approval_id,event,actor_auth_id,actor_app_id,actor_name,detail)
  values(q.id,'rejected',a.auth_id,a.id,a.name,left(p_note,700));
  return v_result;
end;
$$;

create or replace function public.sarraf_cancel_approval_request(
  p_approval_id text,p_command_key text,p_note text default null
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; q public.approval_requests%rowtype; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false);
  select * into q from public.approval_requests where id=p_approval_id for update;
  if not found or q.status<>'pending' then raise exception using errcode='22023',message='approval request is not pending'; end if;
  if q.maker_auth_id<>a.auth_id and a.admin_level<>'owner' then raise exception using errcode='42501',message='request cancellation is not authorized'; end if;
  v_result:=jsonb_build_object('ok',true,'approval_id',q.id,'status','cancelled');
  update public.approval_requests set status='cancelled',checker_auth_id=a.auth_id,checker_app_id=a.id,
    checker_name=a.name,decision_note=left(p_note,700),result=v_result,decided_at=statement_timestamp() where id=q.id;
  insert into public.approval_events(approval_id,event,actor_auth_id,actor_app_id,actor_name,detail)
  values(q.id,'cancelled',a.auth_id,a.id,a.name,left(p_note,700));
  return v_result;
end;
$$;

create or replace function public.sarraf_owner_override_approval(
  p_approval_id text,p_command_key text,p_reason text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; q public.approval_requests%rowtype; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,true,false); perform public.sarraf_assert_writes_open();
  if char_length(btrim(coalesce(p_reason,'')))<12 then raise exception using errcode='22023',message='owner override reason must be at least 12 characters'; end if;
  if not (select owner_override_enabled from public.control_settings where id=true) then raise exception using errcode='42501',message='owner override is disabled'; end if;
  perform pg_advisory_xact_lock(hashtextextended('approval:'||p_approval_id,0));
  select * into q from public.approval_requests where id=p_approval_id for update;
  if not found or q.status<>'pending' then raise exception using errcode='22023',message='approval request is not pending'; end if;
  v_result:=public.sarraf_execute_approval(q,a,true);
  update public.approval_requests set status='executed',checker_auth_id=a.auth_id,checker_app_id=a.id,
    checker_name=a.name,decision_note=left(p_reason,700),owner_override=true,result=v_result,
    decided_at=statement_timestamp(),executed_at=statement_timestamp() where id=q.id;
  insert into public.approval_events(approval_id,event,actor_auth_id,actor_app_id,actor_name,detail)
  values(q.id,'owner_override_executed',a.auth_id,a.id,a.name,left(p_reason,700));
  return v_result;
end;
$$;

create or replace function public.sarraf_update_control_settings(p_settings jsonb,p_command_key text)
returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,true,false);
  update public.control_settings set
    transaction_approval_usd=nullif(p_settings->>'transaction_approval_usd','')::numeric,
    cash_approval_usd=nullif(p_settings->>'cash_approval_usd','')::numeric,
    transfer_approval_usd=nullif(p_settings->>'transfer_approval_usd','')::numeric,
    require_edit_approval=coalesce((p_settings->>'require_edit_approval')::boolean,require_edit_approval),
    require_void_approval=coalesce((p_settings->>'require_void_approval')::boolean,require_void_approval),
    require_unsettle_approval=coalesce((p_settings->>'require_unsettle_approval')::boolean,require_unsettle_approval),
    require_day_close_diff_approval=coalesce((p_settings->>'require_day_close_diff_approval')::boolean,require_day_close_diff_approval),
    owner_override_enabled=coalesce((p_settings->>'owner_override_enabled')::boolean,owner_override_enabled),
    approval_expiry_hours=greatest(1,least(168,coalesce((p_settings->>'approval_expiry_hours')::integer,24))),
    business_timezone=left(coalesce(nullif(btrim(p_settings->>'business_timezone'),''),'Asia/Baghdad'),80),
    updated_by=a.id,updated_at=statement_timestamp()
  where id=true;
  v_result:=public.sarraf_control_snapshot();
  return v_result;
end;
$$;

create or replace function public.sarraf_control_snapshot()
returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; s public.control_settings%rowtype;
begin
  a:=public.sarraf_require_actor(true,false,false);
  select * into s from public.control_settings where id=true;
  return to_jsonb(s)||jsonb_build_object('business_date',(statement_timestamp() at time zone s.business_timezone)::date);
end;
$$;

create or replace function public.sarraf_set_maintenance_mode(
  p_enabled boolean,p_reason text,p_command_key text
) returns jsonb language plpgsql security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_result jsonb;
begin
  a:=public.sarraf_require_actor(true,true,false);
  if char_length(btrim(coalesce(p_reason,'')))<12 then raise exception using errcode='22023',message='maintenance reason must be at least 12 characters'; end if;
  update public.control_settings set maintenance_mode=p_enabled,maintenance_reason=left(btrim(p_reason),700),
    maintenance_changed_by=a.id,maintenance_changed_at=statement_timestamp(),updated_by=a.id,updated_at=statement_timestamp()
  where id=true;
  insert into public.audit(id,date,action,detail)
  values('audit-'||md5(a.id||':'||p_command_key),statement_timestamp(),
    case when p_enabled then 'Emergency Freeze ON' else 'Emergency Freeze OFF' end,left(p_reason,1500));
  v_result:=jsonb_build_object('ok',true,'maintenance_mode',p_enabled,'maintenance_reason',left(p_reason,700));
  return v_result;
end;
$$;

create or replace function public.sarraf_self_profile()
returns jsonb language sql stable security definer
set search_path=pg_catalog,public
as $$
  select to_jsonb(u) from public.app_users u where u.auth_id=auth.uid() limit 1;
$$;

create or replace function public.sarraf_runtime_contract()
returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; s public.control_settings%rowtype;
begin
  a:=public.sarraf_require_actor(true,false,false);
  select * into s from public.control_settings where id=true;
  return jsonb_build_object(
    'ok',true,'contract_version','13f-v1','phase13f_applied',true,
    'maintenance_mode',s.maintenance_mode,'maintenance_reason',s.maintenance_reason,
    'maintenance_changed_at',s.maintenance_changed_at,'generated_at',statement_timestamp()
  );
end;
$$;

create or replace function public.sarraf_inventory_snapshot(
  p_cur_id text,p_as_of timestamptz default null,p_exclude_tx_id text default null
) returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_qty numeric; v_cost numeric;
begin
  a:=public.sarraf_require_actor(true,false,false);
  select
    coalesce(sum(case when type='buy' then amount else -amount end),0),
    coalesce(sum(case when type='buy'
      then coalesce(cost_basis_usd,buy_total,public.sarraf_currency_to_usd(total,against_id))
      else -coalesce(cost_basis_usd,buy_total,0) end),0)
  into v_qty,v_cost from public.txs
  where cur_id=p_cur_id and not deleted and not direct
    and (p_as_of is null or date<=p_as_of)
    and (p_exclude_tx_id is null or id<>p_exclude_tx_id);
  return jsonb_build_object('cur_id',p_cur_id,'qty',v_qty,'cost_usd',v_cost,
    'avg_rate',case when v_qty>0 then v_cost/v_qty else null end,'as_of',p_as_of);
end;
$$;

create or replace function public.sarraf_read_model_snapshot(p_days integer default 30)
returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_days integer:=greatest(7,least(365,coalesce(p_days,30)));
  v_physical jsonb; v_partner jsonb; v_inv_cap jsonb; v_inv_paid jsonb; v_expenses jsonb; v_fees jsonb;
  v_accounts jsonb; v_pending jsonb; v_profit jsonb; v_inventory jsonb; v_recent jsonb; v_daily jsonb;
  v_counts jsonb; v_total numeric; v_today numeric;
begin
  a:=public.sarraf_require_actor(true,false,false);
  select coalesce(jsonb_object_agg(cur_id,amount),'{}'::jsonb) into v_physical
  from (select cur_id,sum(amount) amount from public.ledger group by cur_id) x;

  select coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) into v_partner
  from (select partner_id,cur_id,sum(amount) amount from public.ledger
    where partner_id is not null group by partner_id,cur_id) x;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) into v_inv_cap
  from (select investor_id,cur_id,sum(amount) amount from public.ledger
    where investor_id is not null and type in ('deposit','withdraw') group by investor_id,cur_id) x;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) into v_inv_paid
  from (select investor_id,cur_id,sum(abs(amount)) amount from public.ledger
    where investor_id is not null and type='investor_payout' group by investor_id,cur_id) x;
  select coalesce(jsonb_object_agg(cur_id,amount),'{}'::jsonb) into v_expenses
  from (select cur_id,sum(abs(amount)) amount from public.ledger where type='expense' group by cur_id) x;
  select coalesce(jsonb_object_agg(cur_id,amount),'{}'::jsonb) into v_fees
  from (select cur_id,sum(abs(amount)) amount from public.ledger where type='partner_fee' group by cur_id) x;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) into v_accounts
  from (select user_id,kind,cur_id,sum(amount) amount from public.account_ledger group by user_id,kind,cur_id) x;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) into v_pending
  from (select cp_id,cp_name,type,against_id,sum(total) total,count(*) tx_count from public.txs
    where not deleted and status='pending' group by cp_id,cp_name,type,against_id) x;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) into v_profit
  from (select direct,profit_cur_id cur_id,sum(profit) amount from public.txs
    where not deleted and profit is not null group by direct,profit_cur_id) x;
  select coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) into v_inventory
  from (
    select cur_id,
      sum(case when type='buy' then amount else -amount end) qty,
      sum(case when type='buy'
        then coalesce(cost_basis_usd,buy_total,public.sarraf_currency_to_usd(total,against_id))
        else -coalesce(cost_basis_usd,buy_total,0) end) cost_usd
    from public.txs where not deleted and not direct group by cur_id
  ) x;
  select coalesce(jsonb_agg(to_jsonb(x) order by x.date desc,x.id desc),'[]'::jsonb) into v_recent
  from (select * from public.txs where not deleted order by date desc,id desc limit 12) x;
  select coalesce(jsonb_agg(to_jsonb(x) order by x.date),'[]'::jsonb) into v_daily
  from (
    select d::date date,
      coalesce((select sum(public.sarraf_currency_to_usd(t.profit,t.profit_cur_id)) from public.txs t
        where not t.deleted and t.profit is not null and t.date::date=d::date),0) profit_usd,
      coalesce((select sum(abs(public.sarraf_currency_to_usd(l.amount,l.cur_id))) from public.ledger l
        where l.type='expense' and l.date::date=d::date),0) expense_usd,
      (select count(*) from public.txs t where not t.deleted and t.date::date=d::date) tx_count,
      (select count(*) from public.txs t where not t.deleted and t.type='buy' and t.date::date=d::date) buy_count,
      (select count(*) from public.txs t where not t.deleted and t.type='sell' and t.date::date=d::date) sell_count
    from generate_series(current_date-(v_days-1),current_date,interval '1 day') d
  ) x;
  select jsonb_build_object(
    'active_txs',count(*) filter(where not deleted),
    'pending_txs',count(*) filter(where not deleted and status='pending'),
    'today_txs',count(*) filter(where not deleted and date::date=current_date),
    'ledger_rows',(select count(*) from public.ledger),
    'account_ledger_rows',(select count(*) from public.account_ledger)
  ) into v_counts from public.txs;
  select coalesce(sum(public.sarraf_currency_to_usd(amount,cur_id)),0) into v_total
  from (select cur_id,sum(amount) amount from public.ledger group by cur_id) x;
  select coalesce(sum(public.sarraf_currency_to_usd(profit,profit_cur_id)),0) into v_today
  from public.txs where not deleted and profit is not null and date::date=current_date;
  return jsonb_build_object(
    'generated_at',statement_timestamp(),'physical_by_currency',v_physical,
    'partner_balances',v_partner,'investor_capital',v_inv_cap,'investor_paid',v_inv_paid,
    'self_capital',coalesce((select jsonb_object_agg(cur_id,amount) from (
      select cur_id,sum(amount) amount from public.ledger where owner='self' and type in ('deposit','withdraw') group by cur_id
    ) s),'{}'::jsonb),
    'expenses',v_expenses,'partner_fees',v_fees,'account_balances',v_accounts,
    'pending_customer_balances',v_pending,'profit_totals',v_profit,'inventory',v_inventory,
    'recent_txs',v_recent,'daily',v_daily,'counts',v_counts,
    'total_balance_usd',v_total,'today_profit_usd',v_today
  );
end;
$$;

create or replace function public.sarraf_tx_history_page(
  p_limit integer default 80,p_before_date timestamptz default null,p_before_id text default null,
  p_type text default null,p_status text default null,p_cur_id text default null,
  p_from date default null,p_to date default null,p_search text default null
) returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_limit integer:=greatest(1,least(200,coalesce(p_limit,80)));
  v_items jsonb; v_count bigint; v_totals jsonb; v_last jsonb; v_has boolean;
begin
  a:=public.sarraf_require_actor(true,false,false);
  with filtered as (
    select t.* from public.txs t left join public.app_users u on u.id=t.cp_id
    where not t.deleted
      and (p_type is null or t.type=p_type) and (p_status is null or t.status=p_status)
      and (p_cur_id is null or t.cur_id=p_cur_id)
      and (p_from is null or t.date::date>=p_from) and (p_to is null or t.date::date<=p_to)
      and (p_search is null or btrim(p_search)='' or t.code::text ilike '%'||p_search||'%'
        or coalesce(t.cp_name,u.name,'') ilike '%'||p_search||'%'
        or coalesce(t.note,'') ilike '%'||p_search||'%')
      and (p_before_date is null or (t.date,t.id)<(p_before_date,coalesce(p_before_id,'~')))
    order by t.date desc,t.id desc limit v_limit+1
  ), page as (select * from filtered order by date desc,id desc limit v_limit)
  select coalesce(jsonb_agg(to_jsonb(page) order by date desc,id desc),'[]'::jsonb),
    exists(select 1 from filtered offset v_limit),
    (select jsonb_build_object('date',date,'id',id) from page order by date,id limit 1)
  into v_items,v_has,v_last from page;

  select count(*) into v_count from public.txs t left join public.app_users u on u.id=t.cp_id
  where not t.deleted and (p_type is null or t.type=p_type) and (p_status is null or t.status=p_status)
    and (p_cur_id is null or t.cur_id=p_cur_id) and (p_from is null or t.date::date>=p_from)
    and (p_to is null or t.date::date<=p_to)
    and (p_search is null or btrim(p_search)='' or t.code::text ilike '%'||p_search||'%'
      or coalesce(t.cp_name,u.name,'') ilike '%'||p_search||'%' or coalesce(t.note,'') ilike '%'||p_search||'%');
  select coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) into v_totals from (
    select against_id,sum(total) amount from public.txs t left join public.app_users u on u.id=t.cp_id
    where not t.deleted and (p_type is null or t.type=p_type) and (p_status is null or t.status=p_status)
      and (p_cur_id is null or t.cur_id=p_cur_id) and (p_from is null or t.date::date>=p_from)
      and (p_to is null or t.date::date<=p_to)
      and (p_search is null or btrim(p_search)='' or t.code::text ilike '%'||p_search||'%'
        or coalesce(t.cp_name,u.name,'') ilike '%'||p_search||'%' or coalesce(t.note,'') ilike '%'||p_search||'%')
    group by against_id
  ) x;
  return jsonb_build_object('items',v_items,'has_more',v_has,'next_cursor',v_last,
    'matched_count',v_count,'totals_by_against',v_totals);
end;
$$;

create or replace function public.sarraf_report_range(p_from date default null,p_to date default null)
returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_from date:=coalesce(p_from,current_date-29); v_to date:=coalesce(p_to,current_date); v_daily jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false);
  if v_to<v_from or v_to-v_from>366 then raise exception using errcode='22023',message='invalid report range'; end if;
  select coalesce(jsonb_agg(to_jsonb(x) order by x.date),'[]'::jsonb) into v_daily from (
    select d::date date,
      coalesce((select sum(public.sarraf_currency_to_usd(t.profit,t.profit_cur_id)) from public.txs t
        where not t.deleted and t.profit is not null and t.date::date=d::date),0) profit_usd,
      coalesce((select sum(abs(public.sarraf_currency_to_usd(l.amount,l.cur_id))) from public.ledger l
        where l.type='expense' and l.date::date=d::date),0) expense_usd,
      (select count(*) from public.txs t where not t.deleted and t.date::date=d::date) tx_count,
      (select count(*) from public.txs t where not t.deleted and t.type='buy' and t.date::date=d::date) buy_count,
      (select count(*) from public.txs t where not t.deleted and t.type='sell' and t.date::date=d::date) sell_count
    from generate_series(v_from,v_to,interval '1 day') d
  ) x;
  return jsonb_build_object('from',v_from,'to',v_to,'daily',v_daily,'generated_at',statement_timestamp());
end;
$$;

create or replace function public.sarraf_reconciliation_report()
returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_checks jsonb; v_orphan bigint; v_missing bigint; v_transfer bigint; v_dup bigint; v_fail integer;
begin
  a:=public.sarraf_require_actor(true,false,false);
  select count(*) into v_orphan from public.ledger l where l.reversal_of is not null
    and not exists(select 1 from public.ledger o where o.id=l.reversal_of);
  select count(*) into v_missing from public.txs t where not t.deleted
    and not exists(select 1 from public.ledger l where l.tx_id=t.id);
  select count(*) into v_transfer from (
    select ref_id from public.account_ledger where ref_id is not null group by ref_id having abs(sum(amount))>0.000001
  ) x;
  select count(*) into v_dup from (
    select actor_id,command_key from public.financial_commands group by actor_id,command_key having count(*)>1
  ) x;
  v_checks:=jsonb_build_array(
    jsonb_build_object('name','ledger_reversal_links','status',case when v_orphan=0 then 'PASS' else 'FAIL' end,'count',v_orphan),
    jsonb_build_object('name','transaction_ledger_coverage','status',case when v_missing=0 then 'PASS' else 'FAIL' end,'count',v_missing),
    jsonb_build_object('name','account_transfer_balance','status',case when v_transfer=0 then 'PASS' else 'FAIL' end,'count',v_transfer),
    jsonb_build_object('name','command_idempotency','status',case when v_dup=0 then 'PASS' else 'FAIL' end,'count',v_dup)
  );
  v_fail:=(case when v_orphan>0 then 1 else 0 end)+(case when v_missing>0 then 1 else 0 end)
    +(case when v_transfer>0 then 1 else 0 end)+(case when v_dup>0 then 1 else 0 end);
  return jsonb_build_object('ok',v_fail=0,'failures',v_fail,'checks',v_checks,'generated_at',statement_timestamp());
end;
$$;

create or replace function public.sarraf_system_health()
returns jsonb language plpgsql stable security definer
set search_path=pg_catalog,public
as $$
declare a public.app_users%rowtype; v_recon jsonb; v_runtime jsonb;
begin
  a:=public.sarraf_require_actor(true,false,false);
  v_recon:=public.sarraf_reconciliation_report(); v_runtime:=public.sarraf_runtime_contract();
  return jsonb_build_object('ok',coalesce((v_recon->>'ok')::boolean,false),
    'runtime',v_runtime,'reconciliation',v_recon,'generated_at',statement_timestamp());
end;
$$;

-- Internal routines are never callable from PostgREST.
revoke all on function public.sarraf_command_replay(text,text) from public,anon,authenticated;
revoke all on function public.sarraf_store_command(text,text,text,jsonb) from public,anon,authenticated;
revoke all on function public.sarraf_needs_approval(text,numeric,boolean) from public,anon,authenticated;
revoke all on function public.sarraf_queue_approval(public.app_users,text,text,jsonb,numeric,text,text) from public,anon,authenticated;
revoke all on function public.sarraf_insert_ledger_rows(jsonb,text,text,text) from public,anon,authenticated;
revoke all on function public.sarraf_post_tx_ledger(text,text,text,text) from public,anon,authenticated;
revoke all on function public.sarraf_apply_commit_transactions(jsonb,text,text,text,text,public.app_users,text) from public,anon,authenticated;
revoke all on function public.sarraf_reverse_tx_ledger(text,text,text,text) from public,anon,authenticated;
revoke all on function public.sarraf_apply_edit_transaction(jsonb,text,text,text,public.app_users,text) from public,anon,authenticated;
revoke all on function public.sarraf_apply_void_transaction(text,text,text,text,public.app_users,text) from public,anon,authenticated;
revoke all on function public.sarraf_apply_settlement(text,boolean,boolean,text,text,text,public.app_users,text) from public,anon,authenticated;
revoke all on function public.sarraf_apply_account_move(jsonb,text,text,text,public.app_users,text) from public,anon,authenticated;
revoke all on function public.sarraf_apply_account_transfer(jsonb,text,text,text,public.app_users,text) from public,anon,authenticated;
revoke all on function public.sarraf_apply_close_day(jsonb,text,text,text,public.app_users,text) from public,anon,authenticated;
revoke all on function public.sarraf_execute_approval(public.approval_requests,public.app_users,boolean) from public,anon,authenticated;
revoke all on function public.sarraf_require_actor(boolean,boolean,boolean) from public,anon,authenticated;
revoke all on function public.sarraf_currency_to_usd(numeric,text) from public,anon,authenticated;
revoke all on function public.sarraf_assert_writes_open() from public,anon,authenticated;

-- Public authenticated RPC contract used by the application.
revoke all on function public.sarraf_commit_transactions(jsonb,jsonb,text,text,text,text) from public,anon;
revoke all on function public.sarraf_post_ledger_command(jsonb,text,text,text) from public,anon;
revoke all on function public.sarraf_edit_transaction(jsonb,jsonb,text,text,text) from public,anon;
revoke all on function public.sarraf_void_transaction(text,text,text,text) from public,anon;
revoke all on function public.sarraf_settle_transaction(text,boolean,text,text,text) from public,anon;
revoke all on function public.sarraf_unsettle_transaction(text,text,text,text) from public,anon;
revoke all on function public.sarraf_account_move(jsonb,jsonb,text,text,text) from public,anon;
revoke all on function public.sarraf_account_transfer(jsonb,jsonb,jsonb,text,text,text) from public,anon;
revoke all on function public.sarraf_close_day(jsonb,jsonb,text,text,text) from public,anon;
revoke all on function public.sarraf_save_rates(jsonb,jsonb,text,text,text) from public,anon;
revoke all on function public.sarraf_add_currency(jsonb,text) from public,anon;
revoke all on function public.sarraf_approve_request(text,text,text) from public,anon;
revoke all on function public.sarraf_reject_request(text,text,text) from public,anon;
revoke all on function public.sarraf_cancel_approval_request(text,text,text) from public,anon;
revoke all on function public.sarraf_owner_override_approval(text,text,text) from public,anon;
revoke all on function public.sarraf_update_control_settings(jsonb,text) from public,anon;
revoke all on function public.sarraf_control_snapshot() from public,anon;
revoke all on function public.sarraf_set_maintenance_mode(boolean,text,text) from public,anon;
revoke all on function public.sarraf_self_profile() from public,anon;
revoke all on function public.sarraf_runtime_contract() from public,anon;
revoke all on function public.sarraf_inventory_snapshot(text,timestamptz,text) from public,anon;
revoke all on function public.sarraf_read_model_snapshot(integer) from public,anon;
revoke all on function public.sarraf_tx_history_page(integer,timestamptz,text,text,text,text,date,date,text) from public,anon;
revoke all on function public.sarraf_report_range(date,date) from public,anon;
revoke all on function public.sarraf_reconciliation_report() from public,anon;
revoke all on function public.sarraf_system_health() from public,anon;

grant execute on function public.sarraf_commit_transactions(jsonb,jsonb,text,text,text,text) to authenticated;
grant execute on function public.sarraf_post_ledger_command(jsonb,text,text,text) to authenticated;
grant execute on function public.sarraf_edit_transaction(jsonb,jsonb,text,text,text) to authenticated;
grant execute on function public.sarraf_void_transaction(text,text,text,text) to authenticated;
grant execute on function public.sarraf_settle_transaction(text,boolean,text,text,text) to authenticated;
grant execute on function public.sarraf_unsettle_transaction(text,text,text,text) to authenticated;
grant execute on function public.sarraf_account_move(jsonb,jsonb,text,text,text) to authenticated;
grant execute on function public.sarraf_account_transfer(jsonb,jsonb,jsonb,text,text,text) to authenticated;
grant execute on function public.sarraf_close_day(jsonb,jsonb,text,text,text) to authenticated;
grant execute on function public.sarraf_save_rates(jsonb,jsonb,text,text,text) to authenticated;
grant execute on function public.sarraf_add_currency(jsonb,text) to authenticated;
grant execute on function public.sarraf_approve_request(text,text,text) to authenticated;
grant execute on function public.sarraf_reject_request(text,text,text) to authenticated;
grant execute on function public.sarraf_cancel_approval_request(text,text,text) to authenticated;
grant execute on function public.sarraf_owner_override_approval(text,text,text) to authenticated;
grant execute on function public.sarraf_update_control_settings(jsonb,text) to authenticated;
grant execute on function public.sarraf_control_snapshot() to authenticated;
grant execute on function public.sarraf_set_maintenance_mode(boolean,text,text) to authenticated;
grant execute on function public.sarraf_self_profile() to authenticated;
grant execute on function public.sarraf_runtime_contract() to authenticated;
grant execute on function public.sarraf_inventory_snapshot(text,timestamptz,text) to authenticated;
grant execute on function public.sarraf_read_model_snapshot(integer) to authenticated;
grant execute on function public.sarraf_tx_history_page(integer,timestamptz,text,text,text,text,date,date,text) to authenticated;
grant execute on function public.sarraf_report_range(date,date) to authenticated;
grant execute on function public.sarraf_reconciliation_report() to authenticated;
grant execute on function public.sarraf_system_health() to authenticated;

commit;
