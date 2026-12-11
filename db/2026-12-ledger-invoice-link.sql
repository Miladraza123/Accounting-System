-- ════════════════════════════════════════════════════════════════
-- 2026-12 — Daily Ledger: payment ko invoice se jorna
--
-- Isay Supabase → SQL Editor mein ek dafa chala dein. Dobara chalane se
-- kuch kharab nahi hota. Koi data nahi badalta — sirf ek view aur
-- report ka hisaab.
--
-- Ledger ki line ke andar r[9] (credit — party se aaya) aur r[10]
-- (debit — party ko diya) mein likha hota hai ke raqam ka kitna hissa
-- kis invoice ka hai: [{ "k":"sale"|"svc"|"pur", "id":<uuid>, "no", "a" }].
--  1. invoice_receipts: har invoice par ledger se kitna aaya — Billing is
--     se status (Unpaid / Part paid / Paid) banati hai.
--  2. receivable_aging: jo hissa kisi invoice par likha hai wo usi bill
--     par lagta hai; baqi pehle ki tarah purane bills par (FIFO).
--     Party ka kul balance bilkul nahi badalta.
-- ════════════════════════════════════════════════════════════════

-- ─── 1. Har invoice par ledger se aayi raqam ─────────────────────
create or replace view public.invoice_receipts
with (security_invoker = true) as
select a->>'k'                    as doc_kind,
       (a->>'id')::uuid           as doc_id,
       public.clean_num(a->>'a')  as amount,
       s.sheet_date,
       case when x.i = 9 then nullif(r->>6, '')::uuid else nullif(r->>7, '')::uuid end as party_id
  from public.sheets s
  cross join lateral jsonb_array_elements(s.rows) r
  cross join lateral (values (9), (10)) x(i)
  cross join lateral jsonb_array_elements(
         case when jsonb_typeof(r -> x.i) = 'array' then r -> x.i else '[]'::jsonb end) a
 where s.deleted_at is null
   and jsonb_typeof(r) = 'array'
   and a->>'k' in ('sale', 'svc', 'pur')
   and coalesce(a->>'id', '') ~ '^[0-9a-fA-F-]{36}$';

grant select on public.invoice_receipts to authenticated, service_role;
revoke all on public.invoice_receipts from anon;

-- ─── 2. Aging: invoice par likha hissa usi invoice par ───────────
create or replace function public._ledger_alloc(p_kind text, p_doc uuid, p_party uuid, p_asof date)
returns numeric language sql stable set search_path = public as $$
  select coalesce(sum(amount), 0) from invoice_receipts
   where doc_kind = p_kind and doc_id = p_doc and party_id = p_party and sheet_date <= p_asof;
$$;

-- sirf wo hisse jo isi party ke un bills par likhe hain jo aging mein aate hain
create or replace function public._ledger_alloc_total(p_party uuid, p_asof date)
returns numeric language sql stable set search_path = public as $$
  select coalesce(sum(r.amount), 0) from invoice_receipts r
   where r.party_id = p_party and r.sheet_date <= p_asof
     and ((r.doc_kind = 'sale' and exists (select 1 from vouchers v where v.id = r.doc_id
             and v.party_id = p_party and v.vtype = 'sale' and v.deleted_at is null and v.vdate <= p_asof))
       or (r.doc_kind = 'svc' and exists (select 1 from service_invoices si where si.id = r.doc_id
             and si.party_id = p_party and si.deleted_at is null and si.status <> 'cancelled' and si.sidate <= p_asof)));
$$;

create or replace function public.receivable_aging(p_asof date DEFAULT CURRENT_DATE)
 RETURNS TABLE(party_id uuid, party_name text, party_kind text, doc_kind text, doc_no text, doc_id uuid, doc_date date, due_date date, original numeric, applied numeric, outstanding numeric, days_overdue integer, bucket text)
 LANGUAGE plpgsql
 STABLE
AS $function$
declare
  p        record;
  it       record;
  pool     numeric;   -- jo paisa kisi bill se juda nahi
  take     numeric;
  eff      date;
  d        integer;
  items    jsonb;
  arr      jsonb;
  i        integer;
begin
  for p in
    select pa.id, pa.name, pa.kind, pa.opening, pa.opening_side,
           pa.opening_date, coalesce(pa.credit_days, 0) as cdays
      from parties pa
     where pa.deleted_at is null
       and pa.kind in ('customer', 'supplier', 'both')
  loop
    items := '[]'::jsonb;

    if p.opening_side = 'dr' and clean_num(p.opening) > 0 then
      items := items || jsonb_build_array(jsonb_build_object(
        'kind', 'opening', 'no', 'Opening balance', 'id', null,
        'date', p.opening_date, 'due', p.opening_date,
        'amt', clean_num(p.opening), 'direct', 0, 'ord', 0));
    end if;

    for it in
      select v.id, v.vno, v.vdate, v.due_date, clean_num(v.grand_total) as g,
             clean_num(v.paid) as paid,
             coalesce((select sum(clean_num(sr.grand_total)) from sales_returns sr
                        where sr.sale_id = v.id and sr.deleted_at is null
                          and sr.rdate <= p_asof), 0) as ret,
             public._ledger_alloc('sale', v.id, p.id, p_asof) as alc
        from vouchers v
       where v.party_id = p.id and v.vtype = 'sale'
         and v.deleted_at is null and v.vdate <= p_asof
    loop
      items := items || jsonb_build_array(jsonb_build_object(
        'kind', 'sale', 'no', it.vno, 'id', it.id,
        'date', it.vdate,
        'due', coalesce(it.due_date, it.vdate + p.cdays),
        'amt', it.g, 'direct', it.paid + it.ret + it.alc, 'ord', 1));
    end loop;

    for it in
      select si.id, si.sino, si.sidate, si.due_date, clean_num(si.grand_total) as g,
             clean_num(si.paid) as paid,
             public._ledger_alloc('svc', si.id, p.id, p_asof) as alc
        from service_invoices si
       where si.party_id = p.id and si.deleted_at is null
         and si.status <> 'cancelled' and si.sidate <= p_asof
    loop
      items := items || jsonb_build_array(jsonb_build_object(
        'kind', 'service', 'no', it.sino, 'id', it.id,
        'date', it.sidate, 'due', coalesce(it.due_date, it.sidate + p.cdays),
        'amt', it.g, 'direct', it.paid + it.alc, 'ord', 1));
    end loop;

    for it in
      select v.id, v.vno, v.vdate, clean_num(v.paid) as paid
        from vouchers v
       where v.party_id = p.id and v.vtype = 'purchase'
         and v.deleted_at is null and v.vdate <= p_asof
         and clean_num(v.paid) > 0
    loop
      items := items || jsonb_build_array(jsonb_build_object(
        'kind', 'paid_out', 'no', it.vno, 'id', it.id,
        'date', it.vdate, 'due', it.vdate, 'amt', it.paid, 'direct', 0, 'ord', 1));
    end loop;

    for it in
      select s.sheet_date as d, sum(clean_num(row_data ->> 0)) as amt
        from sheets s, jsonb_array_elements(s.rows) as row_data
       where s.deleted_at is null and s.sheet_date <= p_asof
         and nullif(row_data ->> 7, '')::uuid = p.id
       group by s.sheet_date
    loop
      items := items || jsonb_build_array(jsonb_build_object(
        'kind', 'ledger_dr', 'no', 'Cash paid', 'id', null,
        'date', it.d, 'due', it.d, 'amt', it.amt, 'direct', 0, 'ord', 1));
    end loop;

    pool := 0;

    select coalesce(sum(clean_num(row_data ->> 2)), 0) into take
      from sheets s, jsonb_array_elements(s.rows) as row_data
     where s.deleted_at is null and s.sheet_date <= p_asof
       and nullif(row_data ->> 6, '')::uuid = p.id;
    -- jo hissa kisi khaas invoice par likha hai wo upar usi bill par lag chuka — pool mein dobara nahi
    pool := pool + take - public._ledger_alloc_total(p.id, p_asof);

    select coalesce(sum(clean_num(v.grand_total)), 0) into take
      from vouchers v
     where v.party_id = p.id and v.vtype = 'purchase'
       and v.deleted_at is null and v.vdate <= p_asof;
    pool := pool + take;

    select coalesce(sum(clean_num(sr.grand_total)), 0) into take
      from sales_returns sr
     where sr.party_id = p.id and sr.deleted_at is null
       and sr.sale_id is null and sr.rdate <= p_asof;
    pool := pool + take;

    if p.opening_side <> 'dr' and clean_num(p.opening) > 0 then
      pool := pool + clean_num(p.opening);
    end if;

    select jsonb_agg(x order by (x->>'ord')::int,
                     coalesce((x->>'date')::date, date '2999-12-31'),
                     x->>'no')
      into arr
      from jsonb_array_elements(items) x;
    if arr is null then arr := '[]'::jsonb; end if;

    for i in 0 .. jsonb_array_length(arr) - 1 loop
      declare
        e    jsonb := arr -> i;
        amt  numeric := (e->>'amt')::numeric;
        dir  numeric := (e->>'direct')::numeric;
        left_ numeric;
        used numeric;
      begin
        left_ := amt - least(dir, amt);
        used  := least(dir, amt);

        /* Agar kisi bill par us se ZYADA paisa mil gaya (jaise 80,740 ke
           bill par 1,00,000), to bachi hui raqam party ka advance hai --
           usay pool mein daalte hain taake wo baqi bills par lag sake ya
           aakhir mein advance ban kar dikhe. Pehle yeh raqam gayab ho
           jati thi aur aging ka jama ledger se nahi milta tha. */
        if dir > amt then
          pool := pool + (dir - amt);
        end if;

        if left_ > 0 and pool > 0 then
          take  := least(left_, pool);
          pool  := pool - take;
          left_ := left_ - take;
          used  := used + take;
        end if;

        if left_ > 0.004 then
          eff := coalesce((e->>'due')::date, (e->>'date')::date);
          if eff is null then
            d := null; bucket := 'unknown';
          else
            d := p_asof - eff;
            bucket := case when d <= 0  then 'notdue'
                           when d <= 30 then 'b0'
                           when d <= 60 then 'b30'
                           when d <= 90 then 'b60'
                           else 'b90' end;
          end if;

          party_id     := p.id;
          party_name   := p.name;
          party_kind   := p.kind;
          doc_kind     := e->>'kind';
          doc_no       := e->>'no';
          doc_id       := nullif(e->>'id', '')::uuid;
          doc_date     := (e->>'date')::date;
          due_date     := (e->>'due')::date;
          original     := amt;
          applied      := round(used, 2);
          outstanding  := round(left_, 2);
          days_overdue := d;
          return next;
        end if;
      end;
    end loop;

    if pool > 0.004 then
      party_id     := p.id;
      party_name   := p.name;
      party_kind   := p.kind;
      doc_id       := null;
      doc_date     := null;
      due_date     := null;
      original     := round(pool, 2);
      applied      := 0;
      outstanding  := round(pool, 2);
      days_overdue := null;
      if p.kind = 'supplier' then
        doc_kind := 'payable';  doc_no := 'Payable to supplier';  bucket := 'payable';
      else
        doc_kind := 'advance';  doc_no := 'Customer advance';     bucket := 'advance';
      end if;
      return next;
    end if;
  end loop;
end;
$function$;

revoke execute on function public._ledger_alloc(text, uuid, uuid, date) from public, anon;
revoke execute on function public._ledger_alloc_total(uuid, date) from public, anon;
grant execute on function public._ledger_alloc(text, uuid, uuid, date) to authenticated, service_role;
grant execute on function public._ledger_alloc_total(uuid, date) to authenticated, service_role;

notify pgrst, 'reload schema';
select 'LEDGER INVOICES 2026-12 OK' as result;
