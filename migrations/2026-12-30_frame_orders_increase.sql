-- Vendors can ask for a higher quantity: on a new order (more or less), and on an order in progress (more only).
-- Nothing changes in the order until your side agrees. Replaces one function; no tables or data are touched.
create or replace function planner_private.change_ask(a text, v text, p jsonb) returns void language plpgsql as $$
declare o public.planner_pos := planner_private.po((p->>'id')::uuid,v); begin
  if exists (select 1 from planner_private.items(p->'items') i left join public.planner_po_lines l on l.po_id=o.id and (l.frame,l.size,l.mattress)=(i.f,i.s,i.w) where l.id is null)
    then raise exception 'Only frames in this order can be changed.'; end if;
  if o.status='accepted' and exists (select 1 from public.planner_po_lines l left join planner_private.items(p->'items') i on (l.frame,l.size,l.mattress)=(i.f,i.s,i.w)
    where l.po_id=o.id and coalesce(i.q,0) < l.qty) then raise exception 'This order is in progress. You can only ask for more.'; end if;
  if not exists (select 1 from public.planner_po_lines l left join planner_private.items(p->'items') i on (l.frame,l.size,l.mattress)=(i.f,i.s,i.w)
    where l.po_id=o.id and coalesce(i.q,0) <> l.qty) then raise exception 'The quantity is the same as the order.'; end if;
  update public.planner_pos set change=p->'items' where id=o.id;
  perform planner_private.ev(a,o.vendor,'change asked',p||jsonb_build_object('code',o.code)); end $$;
