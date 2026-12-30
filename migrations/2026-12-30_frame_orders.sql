-- Frame orders: vendor ordering, vendor stock, vehicle loads, checked receiving into DispatchLens.
-- Adds new tables and functions. Existing rows are not changed or deleted.
-- Nobody can read or write the new tables directly: everything goes through the three public functions at the end.
begin;

create schema if not exists planner_private;
revoke all on schema planner_private from public, anon, authenticated;

-- ───────── 1. Tables ─────────
create table public.planner_frames (name text primary key);
insert into public.planner_frames values ('Round'),('Element'),('Metal'),('Square'),('Headboard'),('Golden'),('Nesto'),('Oslo'),('Wooden'),('Base'),('LG'),('Rollease');

create table public.planner_access (            -- your staff who may use the order book
  email text primary key, name text not null, is_owner boolean not null default false);
insert into public.planner_access values
  ('adityaramnani91581@gmail.com','Adi',true), ('aditya@sabiwabi.in','Adi',true),
  ('returns@sabiwabi.in','Hitik',false), ('stock@sabiwabi.in','Sameer',false);

create table public.planner_vendors (
  name text primary key, code text not null unique, supplier text not null,   -- supplier = name written in DispatchLens
  link uuid not null unique default gen_random_uuid(), pin_hash text,
  pin_fails int not null default 0, locked_until timestamptz, last_no int not null default 0);
insert into public.planner_vendors (name,code,supplier) values ('Bunty','BU','Bunty'),('Mahinder','MA','Mahinder'),('Neel','NE','Neel');

create table public.planner_vendor_sessions (
  token_hash text primary key, vendor text not null references public.planner_vendors(name),
  created_at timestamptz not null default now(), expires_at timestamptz not null);

create table public.planner_pos (               -- one row per order
  id uuid primary key default gen_random_uuid(), code text not null unique,
  vendor text not null references public.planner_vendors(name),
  status text not null default 'new' check (status in ('new','accepted','cancelled')),
  due_date date, ready_date date, change jsonb, informed text,
  created_by text not null, created_at timestamptz not null default clock_timestamp(),
  accepted_at timestamptz, closed_at timestamptz, client_id uuid unique);

create table public.planner_po_lines (          -- frames in the order; in progress = qty - ready - sent - received
  id uuid primary key default gen_random_uuid(),
  po_id uuid not null references public.planner_pos(id) on delete cascade,
  frame text not null references public.planner_frames(name),
  size text not null check (size in ('2.5ft','3ft','4ft','5ft','6ft')),
  mattress boolean not null, qty int not null check (qty > 0),
  ready int not null default 0 check (ready >= 0), sent int not null default 0 check (sent >= 0),
  received int not null default 0 check (received >= 0),
  check (ready + sent + received <= qty), unique (po_id, frame, size, mattress));

create table public.planner_vendor_stock (      -- frames a vendor has that are not from an order (a guide only)
  vendor text not null references public.planner_vendors(name), frame text not null references public.planner_frames(name),
  size text not null, mattress boolean not null, qty int not null check (qty >= 0),
  primary key (vendor, frame, size, mattress));

create sequence public.planner_load_no;
create table public.planner_loads (             -- one row per vehicle load
  id uuid primary key default gen_random_uuid(),
  code text not null unique default 'V-' || lpad(nextval('public.planner_load_no')::text, 3, '0'),
  vendor text not null references public.planner_vendors(name), vehicle_no text not null,
  status text not null default 'on_way' check (status in ('on_way','received','cancelled')),
  entered_by text not null, created_at timestamptz not null default now(),
  counted_by text, received_at timestamptz, shipment_id uuid references public.shipments(id) on delete set null,
  client_id uuid unique);
create table public.planner_load_items (
  id uuid primary key default gen_random_uuid(), load_id uuid not null references public.planner_loads(id) on delete cascade,
  frame text not null references public.planner_frames(name), size text not null, mattress boolean not null,
  sent int not null check (sent >= 0), received int, returned_spare int not null default 0,
  unique (load_id, frame, size, mattress));
create table public.planner_load_alloc (        -- which order each loaded frame was counted against
  id bigint generated always as identity primary key,
  item_id uuid not null references public.planner_load_items(id) on delete cascade,
  line_id uuid not null references public.planner_po_lines(id),
  qty int not null, received int, from_ready int not null default 0);

create table public.planner_extras (            -- received, but on no order
  id uuid primary key default gen_random_uuid(), load_id uuid references public.planner_loads(id),
  vendor text not null references public.planner_vendors(name), frame text not null, size text not null, mattress boolean not null,
  qty int not null check (qty > 0), status text not null default 'open' check (status in ('open','ordered','ignored')),
  created_at timestamptz not null default now());

create table public.planner_pickups (
  id uuid primary key default gen_random_uuid(), vendor text not null references public.planner_vendors(name),
  items jsonb not null, for_date date not null, status text not null default 'open' check (status in ('open','refused','done','removed')),
  asked_by text not null, created_at timestamptz not null default now());

create table public.planner_events (            -- who did what, and when
  id bigint generated always as identity primary key, at timestamptz not null default now(),
  actor text not null, vendor text, action text not null, detail jsonb);

create index on public.planner_po_lines (po_id);
create index on public.planner_load_alloc (item_id);
create index on public.planner_load_alloc (line_id);
create index on public.planner_events (at);

do $$ declare t text; begin
  foreach t in array array['planner_frames','planner_access','planner_vendors','planner_vendor_sessions','planner_pos','planner_po_lines',
    'planner_vendor_stock','planner_loads','planner_load_items','planner_load_alloc','planner_extras','planner_pickups','planner_events'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop; end $$;
revoke all on sequence public.planner_load_no from anon, authenticated;

-- ───────── 2. Private working functions ─────────
create function planner_private.ev(a text, v text, act text, d jsonb) returns void language sql as
$$ insert into public.planner_events(actor,vendor,action,detail) values (a,v,act,d) $$;

-- Reads a list of frames [{f,s,w,q}] and refuses anything that is not valid.
create function planner_private.items(j jsonb, allow_zero boolean default false)
returns table (f text, s text, w boolean, q int) language plpgsql as $$
begin
  if j is null or jsonb_typeof(j) <> 'array' or jsonb_array_length(j) > 100 then raise exception 'Frame list is not valid.'; end if;
  if exists (select 1 from jsonb_array_elements(j) e where coalesce(e->>'q','') !~ '^\d{1,4}$'
      or not exists (select 1 from public.planner_frames x where x.name = e->>'f')
      or coalesce(e->>'s','') not in ('2.5ft','3ft','4ft','5ft','6ft') or coalesce(jsonb_typeof(e->'w'),'') <> 'boolean') then
    raise exception 'Please check the frames and quantities.'; end if;
  return query select e->>'f', e->>'s', (e->>'f' <> 'Metal' and (e->>'w')::boolean), sum((e->>'q')::int)::int
    from jsonb_array_elements(j) e group by 1,2,3 having allow_zero or sum((e->>'q')::int) > 0;
end $$;

create function planner_private.spare_add(v text, ff text, ss text, ww boolean, n int) returns void language sql as $$
  insert into public.planner_vendor_stock values (v,ff,ss,ww,greatest(n,0))
  on conflict (vendor,frame,size,mattress) do update set qty = greatest(0, public.planner_vendor_stock.qty + n) $$;

create function planner_private.close_done() returns void language sql as $$
  update public.planner_pos p set closed_at = case when d.done then coalesce(p.closed_at, now()) end
  from (select po_id, bool_and(received = qty) done from public.planner_po_lines group by 1) d
  where d.po_id = p.id and p.status = 'accepted' and (p.closed_at is not null) <> d.done $$;

create function planner_private.po(pid uuid, v text) returns public.planner_pos language plpgsql as $$
declare o public.planner_pos; begin
  select * into o from public.planner_pos where id = pid and (v is null or vendor = v);
  if o.id is null then raise exception 'Order not found.'; end if;
  if o.status = 'cancelled' or o.closed_at is not null then raise exception 'This order is already closed.'; end if;
  return o; end $$;

create function planner_private.po_create(a text, p jsonb) returns uuid language plpgsql as $$
declare v public.planner_vendors; o uuid; run boolean := coalesce((p->>'running')::boolean,false); cid uuid := (p->>'client_id')::uuid; begin
  select id into o from public.planner_pos where client_id = cid; if o is not null then return o; end if;
  update public.planner_vendors set last_no = last_no + 1 where name = p->>'vendor' returning * into v;
  if v.name is null then raise exception 'Choose a vendor.'; end if;
  if not exists (select 1 from planner_private.items(p->'lines')) then raise exception 'Enter at least one quantity.'; end if;
  insert into public.planner_pos(code,vendor,status,due_date,ready_date,created_by,accepted_at,informed,client_id)
  values (v.code||'-'||lpad(v.last_no::text,3,'0'), v.name, case when run then 'accepted' else 'new' end, (p->>'due')::date,
    case when run then (p->>'due')::date end, a, case when run then now() end, case when run then 'Already running' end, cid) returning id into o;
  insert into public.planner_po_lines(po_id,frame,size,mattress,qty) select o,f,s,w,q from planner_private.items(p->'lines');
  if run and p ? 'received' then
    if exists (select 1 from planner_private.items(p->'received') r left join public.planner_po_lines l on l.po_id=o and (l.frame,l.size,l.mattress)=(r.f,r.s,r.w) where l.id is null or r.q > l.qty)
      then raise exception 'Received is more than the order.'; end if;
    update public.planner_po_lines l set received = r.q from planner_private.items(p->'received') r where l.po_id=o and (l.frame,l.size,l.mattress)=(r.f,r.s,r.w);
  end if;
  perform planner_private.close_done(); perform planner_private.ev(a, v.name, 'order created', p);
  return o; end $$;

create function planner_private.po_edit(a text, p jsonb) returns void language plpgsql as $$
declare o public.planner_pos := planner_private.po((p->>'id')::uuid, null); begin
  if not exists (select 1 from planner_private.items(p->'lines')) then raise exception 'Enter at least one quantity.'; end if;
  if exists (select 1 from public.planner_po_lines l left join planner_private.items(p->'lines') i on (l.frame,l.size,l.mattress)=(i.f,i.s,i.w)
     where l.po_id=o.id and coalesce(i.q,0) < l.ready+l.sent+l.received) then raise exception 'Order is less than what is already completed, sent or received.'; end if;
  if exists (select 1 from public.planner_po_lines l join public.planner_load_alloc x on x.line_id=l.id
     where l.po_id=o.id and not exists (select 1 from planner_private.items(p->'lines') i where (l.frame,l.size,l.mattress)=(i.f,i.s,i.w))) then
     raise exception 'A frame that was already sent cannot be removed.'; end if;
  delete from public.planner_po_lines l where l.po_id=o.id and not exists (select 1 from planner_private.items(p->'lines') i where (l.frame,l.size,l.mattress)=(i.f,i.s,i.w));
  insert into public.planner_po_lines(po_id,frame,size,mattress,qty) select o.id,f,s,w,q from planner_private.items(p->'lines')
    on conflict (po_id,frame,size,mattress) do update set qty = excluded.qty;
  update public.planner_pos set due_date=(p->>'due')::date, change=null, informed=null where id=o.id;
  perform planner_private.close_done(); perform planner_private.ev(a,o.vendor,'order edited',p||jsonb_build_object('code',o.code)); end $$;

create function planner_private.po_cancel(a text, pid uuid) returns void language plpgsql as $$
declare o public.planner_pos := planner_private.po(pid,null); r record; begin
  if exists (select 1 from public.planner_po_lines where po_id=o.id and sent>0) then raise exception 'Frames from this order are on a vehicle. Receive them first.'; end if;
  for r in select * from public.planner_po_lines where po_id=o.id and ready>0 loop
    perform planner_private.spare_add(o.vendor,r.frame,r.size,r.mattress,r.ready); end loop;
  update public.planner_po_lines set ready=0 where po_id=o.id;
  update public.planner_pos set status='cancelled', closed_at=now(), change=null where id=o.id;
  perform planner_private.ev(a,o.vendor,'order cancelled',jsonb_build_object('code',o.code)); end $$;

create function planner_private.po_accept(a text, v text, pid uuid, d date) returns void language plpgsql as $$
declare o public.planner_pos := planner_private.po(pid,v); begin
  if o.status='accepted' then return; end if;
  if o.change is not null then raise exception 'A change was asked for. It needs a reply first.'; end if;
  if d is null then raise exception 'Choose a ready date.'; end if;
  update public.planner_pos set status='accepted', accepted_at=now(), ready_date=d where id=o.id;
  perform planner_private.ev(a,o.vendor,'order accepted',jsonb_build_object('code',o.code,'ready',d)); end $$;

create function planner_private.change_ask(a text, v text, p jsonb) returns void language plpgsql as $$
declare o public.planner_pos := planner_private.po((p->>'id')::uuid,v); begin
  if o.status<>'new' then raise exception 'This order is already accepted.'; end if;
  if exists (select 1 from planner_private.items(p->'items') i left join public.planner_po_lines l on l.po_id=o.id and (l.frame,l.size,l.mattress)=(i.f,i.s,i.w) where l.id is null or i.q>l.qty)
    then raise exception 'You cannot ask for more than the order.'; end if;
  update public.planner_pos set change=p->'items' where id=o.id;
  perform planner_private.ev(a,o.vendor,'change asked',p||jsonb_build_object('code',o.code)); end $$;

create function planner_private.change_reply(a text, pid uuid, agree boolean) returns void language plpgsql as $$
declare o public.planner_pos := planner_private.po(pid,null); begin
  if o.change is null then return; end if;
  if agree then
    delete from public.planner_po_lines l where l.po_id=o.id and not exists (select 1 from planner_private.items(o.change) i where (l.frame,l.size,l.mattress)=(i.f,i.s,i.w));
    update public.planner_po_lines l set qty=i.q from planner_private.items(o.change) i where l.po_id=o.id and (l.frame,l.size,l.mattress)=(i.f,i.s,i.w);
    if not exists (select 1 from public.planner_po_lines where po_id=o.id) then update public.planner_pos set status='cancelled', closed_at=now() where id=o.id; end if;
  end if;
  update public.planner_pos set change=null where id=o.id;
  perform planner_private.ev(a,o.vendor,case when agree then 'change agreed' else 'change refused' end,jsonb_build_object('code',o.code,'change',o.change)); end $$;

-- Marks frames completed: all of them, or only the ones listed.
create function planner_private.complete(a text, v text, p jsonb) returns void language plpgsql as $$
declare o public.planner_pos := planner_private.po((p->>'id')::uuid,v); begin
  if o.status<>'accepted' then raise exception 'Accept the order first.'; end if;
  if p ? 'items' then
    if exists (select 1 from planner_private.items(p->'items') i left join public.planner_po_lines l on l.po_id=o.id and (l.frame,l.size,l.mattress)=(i.f,i.s,i.w) where l.id is null or i.q>l.qty-l.ready-l.sent-l.received)
      then raise exception 'That is more than what is in progress.'; end if;
    update public.planner_po_lines l set ready=l.ready+i.q from planner_private.items(p->'items') i where l.po_id=o.id and (l.frame,l.size,l.mattress)=(i.f,i.s,i.w);
  else update public.planner_po_lines set ready=qty-sent-received where po_id=o.id; end if;
  perform planner_private.ev(a,o.vendor,'marked completed',p||jsonb_build_object('code',o.code)); end $$;

create function planner_private.stock_set(a text, v text, p jsonb) returns void language plpgsql as $$
begin
  insert into public.planner_vendor_stock select v,f,s,w,q from planner_private.items(jsonb_build_array(p),true)
    on conflict (vendor,frame,size,mattress) do update set qty=excluded.qty;
  perform planner_private.ev(a,v,'stock entered',p); end $$;

-- Vehicle load: takes completed frames first, oldest order first. Never blocks because of vendor stock.
create function planner_private.load_create(a text, v text, p jsonb) returns uuid language plpgsql as $$
declare lid uuid; it record; ln record; iid uuid; n int; x int; sp int; cid uuid := (p->>'client_id')::uuid; veh text := upper(trim(coalesce(p->>'vehicle',''))); begin
  select id into lid from public.planner_loads where client_id=cid; if lid is not null then return lid; end if;
  if not exists (select 1 from public.planner_vendors where name=v) then raise exception 'Choose a vendor.'; end if;
  if veh='' or length(veh)>20 then raise exception 'Enter the vehicle number.'; end if;
  if not exists (select 1 from planner_private.items(p->'items')) then raise exception 'Enter at least one frame.'; end if;
  insert into public.planner_loads(vendor,vehicle_no,entered_by,client_id) values (v,veh,a,cid) returning id into lid;
  for it in select * from planner_private.items(p->'items') loop
    insert into public.planner_load_items(load_id,frame,size,mattress,sent) values (lid,it.f,it.s,it.w,it.q) returning id into iid;
    n := it.q;
    for ln in select l.* from public.planner_po_lines l join public.planner_pos o on o.id=l.po_id where o.vendor=v and o.status='accepted' and o.closed_at is null
        and (l.frame,l.size,l.mattress)=(it.f,it.s,it.w) and l.ready>0 order by o.created_at loop
      x := least(n,ln.ready); exit when x=0;
      update public.planner_po_lines set ready=ready-x, sent=sent+x where id=ln.id;
      insert into public.planner_load_alloc(item_id,line_id,qty) values (iid,ln.id,x); n := n-x; end loop;
    select qty into sp from public.planner_vendor_stock where (vendor,frame,size,mattress)=(v,it.f,it.s,it.w);
    if coalesce(sp,0)>0 and n>0 then perform planner_private.spare_add(v,it.f,it.s,it.w,-least(sp,n)); end if;
    for ln in select l.*, l.qty-l.ready-l.sent-l.received prog from public.planner_po_lines l join public.planner_pos o on o.id=l.po_id where o.vendor=v and o.status='accepted' and o.closed_at is null
        and (l.frame,l.size,l.mattress)=(it.f,it.s,it.w) and l.qty-l.ready-l.sent-l.received>0 order by o.created_at loop
      x := least(n,ln.prog); exit when x=0;
      update public.planner_po_lines set sent=sent+x where id=ln.id;
      insert into public.planner_load_alloc(item_id,line_id,qty) values (iid,ln.id,x); n := n-x; end loop;
  end loop;
  update public.planner_pickups set status='done' where vendor=v and status in ('open','refused');
  perform planner_private.ev(a,v,'vehicle loaded',p||jsonb_build_object('load',lid));
  return lid; end $$;

create function planner_private.load_cancel(a text, v text, lid uuid) returns void language plpgsql as $$
declare t public.planner_loads; r record; begin
  select * into t from public.planner_loads where id=lid and (v is null or vendor=v);
  if t.id is null then raise exception 'Vehicle not found.'; end if;
  if t.status<>'on_way' then raise exception 'This vehicle was already received. It cannot be changed.'; end if;
  for r in select i.*, i.sent-coalesce((select sum(qty) from public.planner_load_alloc where item_id=i.id),0)::int un from public.planner_load_items i where load_id=lid loop
    if r.un>0 then perform planner_private.spare_add(t.vendor,r.frame,r.size,r.mattress,r.un); end if; end loop;
  update public.planner_po_lines l set sent=l.sent-x.q, ready=l.ready+x.q
    from (select z.line_id, sum(z.qty)::int q from public.planner_load_alloc z join public.planner_load_items i on i.id=z.item_id where i.load_id=lid group by 1) x where l.id=x.line_id;
  update public.planner_loads set status='cancelled' where id=lid;
  perform planner_private.ev(a,t.vendor,'load cancelled',jsonb_build_object('load',t.code)); end $$;

-- Receiving. Without "confirm", a count that does not match (or looks like a double entry) writes nothing and returns the differences.
create function planner_private.load_receive(a text, uid uuid, p jsonb) returns jsonb language plpgsql as $$
declare t public.planner_loads; r record; z record; ln record; n int; y int; j int; g int; dif jsonb; dup boolean; sid uuid; tot int; iid uuid; sup text; begin
  select * into t from public.planner_loads where id=(p->>'id')::uuid;
  if t.id is null then raise exception 'Vehicle not found.'; end if;
  if t.status<>'on_way' then raise exception 'This vehicle was already received.'; end if;
  create temp table if not exists cnt (f text, s text, w boolean, q int) on commit drop; truncate cnt;
  insert into cnt select * from planner_private.items(p->'counts',true);
  if exists (select 1 from public.planner_load_items i where i.load_id=t.id and not exists (select 1 from cnt c where (c.f,c.s,c.w)=(i.frame,i.size,i.mattress)))
    then raise exception 'Enter a count for every frame. Put 0 if none came.'; end if;
  select supplier into sup from public.planner_vendors where name=t.vendor;
  select coalesce(sum(q),0) into tot from cnt;
  select jsonb_agg(jsonb_build_object('f',c.f,'s',c.s,'w',c.w,'sent',coalesce(i.sent,0),'counted',c.q)) into dif
    from cnt c left join public.planner_load_items i on i.load_id=t.id and (i.frame,i.size,i.mattress)=(c.f,c.s,c.w) where c.q<>coalesce(i.sent,0);
  dup := tot>0 and exists (select 1 from public.shipments s where s.supplier in (sup, case when sup='Neel' then 'Sabi Wabi' else sup end) and coalesce(s.status,'')<>'deleted'
      and s.created_at>=t.created_at-interval '1 day' and not exists (select 1 from public.planner_loads k where k.shipment_id=s.id)
      and (select sum(pieces) from public.shipment_items where shipment_id=s.id)=tot);
  if (dif is not null or dup) and not coalesce((p->>'confirm')::boolean,false) then
    return jsonb_build_object('added',false,'differences',coalesce(dif,'[]'::jsonb),'maybe_double',dup); end if;

  for r in select c.*, i.id item, coalesce(i.sent,0) sent from cnt c left join public.planner_load_items i on i.load_id=t.id and (i.frame,i.size,i.mattress)=(c.f,c.s,c.w) loop
    iid := r.item;
    if iid is null then continue when r.q=0; insert into public.planner_load_items(load_id,frame,size,mattress,sent) values (t.id,r.f,r.s,r.w,0) returning id into iid; end if;
    n := r.q; j := 0;
    for z in select x.* from public.planner_load_alloc x join public.planner_po_lines l on l.id=x.line_id join public.planner_pos o on o.id=l.po_id where x.item_id=iid order by o.created_at, x.id loop
      y := least(n,z.qty); n := n-y; j := j+z.qty;
      update public.planner_po_lines set sent=sent-z.qty, received=received+y, ready=ready+z.qty-y where id=z.line_id;
      update public.planner_load_alloc set received=y where id=z.id; end loop;
    g := greatest(0, r.sent-j-n);                                   -- frames on no order that did not come go back to vendor stock
    if g>0 then perform planner_private.spare_add(t.vendor,r.f,r.s,r.w,g); end if;
    for ln in select l.*, l.qty-l.sent-l.received can from public.planner_po_lines l join public.planner_pos o on o.id=l.po_id where o.vendor=t.vendor and o.status='accepted' and o.closed_at is null
        and (l.frame,l.size,l.mattress)=(r.f,r.s,r.w) and l.qty-l.sent-l.received>0 and n>0 order by o.created_at loop
      -- only frames that came beyond what was counted against orders reach here
      y := least(n,ln.can); exit when y=0 or r.q<=j;
      insert into public.planner_load_alloc(item_id,line_id,qty,received,from_ready) values (iid,ln.id,0,y,greatest(0,y-(ln.can-ln.ready)));
      update public.planner_po_lines set received=received+y, ready=ready-greatest(0,y-(ln.can-ln.ready)) where id=ln.id; n := n-y; end loop;
    if n>0 then insert into public.planner_extras(load_id,vendor,frame,size,mattress,qty) values (t.id,t.vendor,r.f,r.s,r.w,n); end if;
    update public.planner_load_items set received=r.q, returned_spare=g where id=iid;
  end loop;

  if tot>0 then                                                      -- the DispatchLens inward, same format as its own form
    insert into public.shipments(supplier,vehicle_no,notes,created_by) values (sup,t.vehicle_no,'Frame orders '||t.code,uid) returning id into sid;
    insert into public.shipment_items(shipment_id,category,shape,size,mattress,pieces)
      select sid,'bed',f, case s when '4ft' then 'Double ' when '5ft' then 'Queen ' when '6ft' then 'King ' else 'Single ' end||s,
        case when f='Metal' then null when w then 'With Mattress' else 'Without Mattress' end, q from cnt where q>0; end if;
  update public.planner_loads set status='received', counted_by=a, received_at=now(), shipment_id=sid where id=t.id;
  perform planner_private.close_done();
  perform planner_private.ev(a,t.vendor,'vehicle received',jsonb_build_object('load',t.code,'counts',p->'counts','differences',dif,'inward',sid));
  return jsonb_build_object('added',true,'pieces',tot); end $$;

-- Owner only: takes a wrong count back out of DispatchLens and puts the vehicle back to "on the way" for a recount.
create function planner_private.load_undo(a text, lid uuid) returns void language plpgsql as $$
declare t public.planner_loads; r record; begin
  select * into t from public.planner_loads where id=lid;
  if t.id is null or t.status<>'received' then raise exception 'Only a received vehicle can be undone.'; end if;
  if exists (select 1 from public.planner_extras where load_id=lid and status='ordered') then raise exception 'Extra frames from this vehicle were already added as an order.'; end if;
  begin
    for r in select x.* from public.planner_load_alloc x join public.planner_load_items i on i.id=x.item_id where i.load_id=lid loop
      if r.qty>0 then update public.planner_po_lines set received=received-r.received, sent=sent+r.qty, ready=ready-(r.qty-r.received) where id=r.line_id;
      else update public.planner_po_lines set received=received-r.received, ready=ready+r.from_ready where id=r.line_id; end if; end loop;
  exception when check_violation then raise exception 'Frames from this vehicle have already moved on. It cannot be undone.'; end;
  for r in select * from public.planner_load_items where load_id=lid and returned_spare>0 loop perform planner_private.spare_add(t.vendor,r.frame,r.size,r.mattress,-r.returned_spare); end loop;
  delete from public.planner_load_alloc x using public.planner_load_items i where i.id=x.item_id and i.load_id=lid and x.qty=0;
  update public.planner_load_alloc x set received=null from public.planner_load_items i where i.id=x.item_id and i.load_id=lid;
  delete from public.planner_extras where load_id=lid; delete from public.planner_load_items where load_id=lid and sent=0;
  update public.planner_load_items set received=null, returned_spare=0 where load_id=lid;
  update public.shipments set status='deleted', updated_at=now() where id=t.shipment_id;
  update public.planner_loads set status='on_way', counted_by=null, received_at=null, shipment_id=null where id=lid;
  perform planner_private.close_done(); perform planner_private.ev(a,t.vendor,'receiving undone',jsonb_build_object('load',t.code,'inward',t.shipment_id)); end $$;

create function planner_private.extra_resolve(a text, eid uuid, make_order boolean) returns void language plpgsql as $$
declare e public.planner_extras; ls jsonb; begin
  update public.planner_extras set status=case when make_order then 'ordered' else 'ignored' end where id=eid and status='open' returning * into e;
  if e.id is null then return; end if;
  if make_order then ls := jsonb_build_array(jsonb_build_object('f',e.frame,'s',e.size,'w',e.mattress,'q',e.qty));
    perform planner_private.po_create(a, jsonb_build_object('vendor',e.vendor,'running',true,'lines',ls,'received',ls)); end if;
  perform planner_private.ev(a,e.vendor,'extra '||case when make_order then 'ordered' else 'ignored' end,to_jsonb(e)); end $$;

-- What a screen shows. A vendor gets only their own rows.
create function planner_private.state(v text) returns jsonb language sql stable as $$
  select jsonb_build_object('now',now(),'frames',(select jsonb_agg(name order by name) from public.planner_frames),
  'orders',coalesce((select jsonb_agg(jsonb_build_object('id',o.id,'code',o.code,'vendor',o.vendor,'status',o.status,'due',o.due_date,'ready',o.ready_date,'change',o.change,'informed',o.informed,
      'by',o.created_by,'at',o.created_at,'closed',o.closed_at,'lines',(select jsonb_agg(jsonb_build_object('id',l.id,'f',l.frame,'s',l.size,'w',l.mattress,'q',l.qty,'ready',l.ready,'sent',l.sent,'recv',l.received) order by l.frame,l.size,l.mattress desc) from public.planner_po_lines l where l.po_id=o.id)) order by o.created_at)
    from public.planner_pos o where (v is null or o.vendor=v) and (o.closed_at is null or o.closed_at>now()-interval '60 days')),'[]'),
  'loads',coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'code',t.code,'vendor',t.vendor,'vehicle',t.vehicle_no,'status',t.status,'by',t.entered_by,'at',t.created_at,'counted_by',t.counted_by,'received_at',t.received_at,
      'items',(select jsonb_agg(jsonb_build_object('f',i.frame,'s',i.size,'w',i.mattress,'sent',i.sent,'recv',i.received) order by i.frame,i.size) from public.planner_load_items i where i.load_id=t.id)) order by t.created_at desc)
    from public.planner_loads t where (v is null or t.vendor=v) and t.status<>'cancelled' and (t.status='on_way' or t.created_at>now()-interval '60 days')),'[]'),
  'stock',coalesce((select jsonb_agg(jsonb_build_object('vendor',k.vendor,'f',k.frame,'s',k.size,'w',k.mattress,'q',k.qty)) from public.planner_vendor_stock k where (v is null or k.vendor=v) and k.qty>0),'[]'),
  'pickups',coalesce((select jsonb_agg(jsonb_build_object('id',u.id,'vendor',u.vendor,'items',u.items,'date',u.for_date,'status',u.status,'by',u.asked_by)) from public.planner_pickups u where (v is null or u.vendor=v) and u.status in ('open','refused')),'[]')) $$;

-- ───────── 3. The three doors into the system ─────────
-- (a) Your staff, signed in with Google
create function public.planner_staff(action text, p jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me public.planner_access; res jsonb := '{}'; pid uuid := (p->>'id')::uuid; begin
  select x.* into me from auth.users u join public.planner_access x on x.email=lower(u.email) where u.id=auth.uid() and u.email_confirmed_at is not null;
  if me.email is null then raise exception 'You do not have access to frame orders.' using errcode='42501'; end if;
  if action<>'state' then perform pg_advisory_xact_lock(74210);
    if action in ('undo','pin') and not me.is_owner then raise exception 'Only Adi can do this.' using errcode='42501'; end if;
    case action
      when 'create' then res := jsonb_build_object('id',planner_private.po_create(me.name,p));
      when 'edit' then perform planner_private.po_edit(me.name,p);
      when 'cancel' then perform planner_private.po_cancel(me.name,pid);
      when 'accept' then perform planner_private.po_accept(me.name,null,pid,(p->>'date')::date);
      when 'change_reply' then perform planner_private.change_reply(me.name,pid,(p->>'agree')::boolean);
      when 'complete' then perform planner_private.complete(me.name,null,p);
      when 'informed' then update public.planner_pos set informed=case p->>'how' when 'call' then 'Called by '||me.name else 'Notified on WhatsApp' end where id=pid;
      when 'load' then res := jsonb_build_object('id',planner_private.load_create(me.name,p->>'vendor',p));
      when 'load_cancel' then perform planner_private.load_cancel(me.name,null,pid);
      when 'receive' then res := planner_private.load_receive(me.name,auth.uid(),p);
      when 'undo' then perform planner_private.load_undo(me.name,pid);
      when 'extra' then perform planner_private.extra_resolve(me.name,pid,(p->>'order')::boolean);
      when 'pickup' then
        if not exists (select 1 from planner_private.items(p->'items')) or not exists (select 1 from public.planner_vendors where name=p->>'vendor') then raise exception 'Choose a vendor and at least one frame.'; end if;
        update public.planner_pickups set status='removed' where vendor=p->>'vendor' and status in ('open','refused');
        insert into public.planner_pickups(vendor,items,for_date,asked_by) values (p->>'vendor',p->'items',(p->>'date')::date,me.name);
        perform planner_private.ev(me.name,p->>'vendor','pickup asked',p);
      when 'pickup_remove' then update public.planner_pickups set status='removed' where id=pid;
      when 'pin' then
        if coalesce(p->>'pin','') !~ '^\d{4}$' then raise exception 'PIN must be 4 digits.'; end if;
        update public.planner_vendors set pin_hash=extensions.crypt(p->>'pin',extensions.gen_salt('bf')), pin_fails=0, locked_until=null,
          link=case when coalesce((p->>'new_link')::boolean,false) then gen_random_uuid() else link end where name=p->>'vendor';
        if not found then raise exception 'Choose a vendor.'; end if;
        delete from public.planner_vendor_sessions where vendor=p->>'vendor';
        perform planner_private.ev(me.name,p->>'vendor','pin changed',null);
      else raise exception 'Unknown action.';
    end case; end if;
  return res || planner_private.state(null) || jsonb_build_object('me',jsonb_build_object('name',me.name,'owner',me.is_owner),
    'extras',coalesce((select jsonb_agg(jsonb_build_object('id',e.id,'vendor',e.vendor,'f',e.frame,'s',e.size,'w',e.mattress,'q',e.qty,'at',e.created_at)) from public.planner_extras e where e.status='open'),'[]'),
    'vendors',(select jsonb_agg(jsonb_build_object('name',n.name,'code',n.code,'link',n.link,'has_pin',n.pin_hash is not null) order by n.name) from public.planner_vendors n));
end $$;

-- (b) Vendor sign-in: private link + PIN. Five wrong PINs lock the link for 15 minutes.
create function public.planner_vendor_login(link uuid, pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v public.planner_vendors; tok text; begin
  select * into v from public.planner_vendors n where n.link=planner_vendor_login.link for update;
  if v.name is null or v.pin_hash is null then return jsonb_build_object('error','This link does not work. Please ask Sabi Wabi for a new one.'); end if;
  if v.locked_until>now() then return jsonb_build_object('error','Too many wrong PINs. Please try again after 15 minutes.'); end if;
  if extensions.crypt(coalesce(pin,''),v.pin_hash)<>v.pin_hash then
    update public.planner_vendors set pin_fails=case when pin_fails>=4 then 0 else pin_fails+1 end, locked_until=case when pin_fails>=4 then now()+interval '15 minutes' end where name=v.name;
    return jsonb_build_object('error','Wrong PIN.'); end if;
  update public.planner_vendors set pin_fails=0, locked_until=null where name=v.name;
  delete from public.planner_vendor_sessions where expires_at<now();
  tok := encode(extensions.gen_random_bytes(32),'hex');
  insert into public.planner_vendor_sessions(token_hash,vendor,expires_at) values (encode(extensions.digest(tok,'sha256'),'hex'),v.name,now()+interval '60 days');
  return jsonb_build_object('session',tok,'vendor',v.name); end $$;

-- (c) Everything a signed-in vendor can do, always limited to their own rows
create function public.planner_vendor(session text, action text, p jsonb default '{}') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v text; pid uuid := (p->>'id')::uuid; begin
  select s.vendor into v from public.planner_vendor_sessions s where s.token_hash=encode(extensions.digest(coalesce(session,''),'sha256'),'hex') and s.expires_at>now();
  if v is null then return jsonb_build_object('error','signed_out'); end if;
  if action<>'state' then perform pg_advisory_xact_lock(74210);
    case action
      when 'accept' then perform planner_private.po_accept(v,v,pid,(p->>'date')::date);
      when 'change' then perform planner_private.change_ask(v,v,p);
      when 'complete' then perform planner_private.complete(v,v,p);
      when 'stock' then perform planner_private.stock_set(v,v,p);
      when 'load' then perform planner_private.load_create(v,v,p);
      when 'load_cancel' then perform planner_private.load_cancel(v,v,pid);
      when 'pickup_refuse' then update public.planner_pickups set status='refused' where id=pid and vendor=v and status='open';
      else raise exception 'Unknown action.';
    end case; end if;
  return planner_private.state(v) || jsonb_build_object('vendor',v); end $$;

revoke all on all functions in schema planner_private from public, anon, authenticated;
revoke all on function public.planner_staff(text,jsonb) from public, anon, authenticated;
revoke all on function public.planner_vendor_login(uuid,text) from public, anon, authenticated;
revoke all on function public.planner_vendor(text,text,jsonb) from public, anon, authenticated;
grant execute on function public.planner_staff(text,jsonb) to authenticated;
grant execute on function public.planner_vendor_login(uuid,text) to anon, authenticated;
grant execute on function public.planner_vendor(text,text,jsonb) to anon, authenticated;

-- ───────── 4. Planner stock views: ignore deleted inwards, as DispatchLens already does ─────────
create or replace view public.planner_v_inward with (security_invoker=on) as
  select shape, size, mattress, sum(pieces)::integer as pieces from (
    select si.shape, si.size, si.mattress, si.pieces from public.shipment_items si join public.shipments s on s.id=si.shipment_id where coalesce(s.status,'')<>'deleted'
    union all select o.shape, o.size, o.mattress, o.pieces from public.opening_stock o where o.entry_type='raw'::public.opening_entry_type) x
  group by shape, size, mattress;
create or replace view public.planner_v_recent_shipments with (security_invoker=on) as
  select s.id, s.supplier, s.created_at, coalesce(sum(si.pieces),0)::integer as pieces, string_agg(si.shape||' '||si.size||' x'||si.pieces, ', ') as items
  from public.shipments s left join public.shipment_items si on si.shipment_id=s.id
  where s.created_at>=now()-interval '10 days' and coalesce(s.status,'')<>'deleted' group by s.id, s.supplier, s.created_at order by s.created_at desc;

commit;
