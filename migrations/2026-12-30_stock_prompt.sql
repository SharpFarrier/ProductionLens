-- "We already have enough stock" prompt before a new frame order.
-- Read-only on DispatchLens tables, same formula as its Stock tab: stock = boxes with status "stocked";
-- target = 20 days x (pieces dispatched in the last 30 days / days with at least 10 orders).
-- Adds one small table and one function. No existing table, data or function is changed.

-- SKUs that have no box linked to a frame yet. The link in packed_units always wins; this is only the fallback.
create table public.planner_sku_frames (
  sku text primary key, frame text not null references public.planner_frames(name),
  size text not null check (size in ('2.5ft','3ft','4ft','5ft','6ft')), mattress boolean not null);
alter table public.planner_sku_frames enable row level security;
revoke all on public.planner_sku_frames from anon, authenticated;
insert into public.planner_sku_frames values
  ('L2-W-BR-RF-2','Round','2.5ft',true), ('ME-B-BL-NS-5','Nesto','5ft',false), ('L2-B-BL-HW3-5','Wooden','5ft',true), ('L2-B-BL-FW3-4','Wooden','4ft',true),
  ('L2-IV-BL-EL-6','Element','6ft',true), ('L3-B-BL-HB-3','Headboard','3ft',true), ('L3-W-BL-NX-2','Square','2.5ft',true), ('L3-W-BL-NX-3','Square','3ft',true);

create function public.planner_stock_check(items jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare days int; res jsonb; since timestamptz := (((now() at time zone 'Asia/Kolkata')::date - 30)::timestamp at time zone 'Asia/Kolkata'); begin
  if not exists (select 1 from auth.users u join public.planner_access x on x.email=lower(u.email) where u.id=auth.uid() and u.email_confirmed_at is not null) then
    raise exception 'You do not have access to frame orders.' using errcode='42501'; end if;
  select greatest(1,count(*)) into days from (select 1 from public.dispatch_orders o where o.is_dispatched and o.dispatched_at>=since and coalesce(nullif(o.barcode_sku,''),nullif(o.sku,'')) is not null
    group by (o.dispatched_at at time zone 'UTC')::date having count(*)>=10) d;
  with sold as (select coalesce(nullif(o.barcode_sku,''),nullif(o.sku,'')) sku, sum(coalesce(nullif(o.qty,0),1)) n from public.dispatch_orders o where o.is_dispatched and o.dispatched_at>=since group by 1),
  boxes as (select u.sku, count(*) n from public.packed_units u where u.status='stocked' group by 1),
  links as (select distinct on (sku) sku, f, s, w from (
      select u.sku, case p.shape when 'Rexine Square' then 'Square' else p.shape end f, substring(p.size from '[0-9.]+ft') s, (p.shape<>'Metal' and coalesce(p.mattress,'')='With Mattress') w, count(*) n
      from public.packed_units u join public.pieces p on p.id=u.piece_id where p.shape is not null and p.size is not null group by 1,2,3,4) z order by sku, n desc),
  skus as (select k.sku, coalesce(l.f,m.frame) f, coalesce(l.s,m.size) s, coalesce(l.w,m.mattress) w, coalesce(b.n,0)::int stock, ceil(coalesce(d.n,0)*20.0/days)::int target
      from (select sku from sold union select sku from boxes) k left join sold d using (sku) left join boxes b using (sku) left join links l using (sku) left join public.planner_sku_frames m using (sku)),
  frames as (select f, s, w, sum(stock)::int stock, sum(target)::int target,
      coalesce(jsonb_agg(jsonb_build_object('sku',sku,'stock',stock,'target',target) order by target-stock desc) filter (where stock<target),'[]') short from skus where f is not null group by 1,2,3)
  select coalesce(jsonb_agg(jsonb_build_object('f',i.f,'s',i.s,'w',i.w,'q',i.q,'stock',x.stock,'target',x.target,'short',x.short) order by i.f,i.s,i.w),'[]') into res
    from planner_private.items(items) i join frames x on (x.f,x.s,x.w)=(i.f,i.s,i.w) where x.stock>0 and x.stock>=x.target;
  return res; end $$;
revoke all on function public.planner_stock_check(jsonb) from public, anon, authenticated;
grant execute on function public.planner_stock_check(jsonb) to authenticated;
