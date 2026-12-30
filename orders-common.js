/* Shared by the staff page (orders.html) and the vendor page (vendor.html). */
'use strict';
const SB_URL='https://hjjovblqvzpcpijtrmer.supabase.co';
const SB_KEY='eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Imhqam92YmxxdnpwY3BpanRybWVyIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODA0ODI0OTcsImV4cCI6MjA5NjA1ODQ5N30.HUsT0wEy4gMPV-BRHpS5j7e8QlRm-ikvCsCNWFUiZVo';
/* Receiving is OFF for now: orders are tracked up to "sent" and nothing is written to DispatchLens. true = count and receive vehicles here. */
const RECEIVING=false;
const SIZES=['2.5ft','3ft','4ft','5ft','6ft'],TRUCK='MH 03 CV 0842',BIG_LOAD=120;
const $=s=>document.querySelector(s);
const E=s=>String(s??'').replace(/[&<>"']/g,c=>'&#'+c.charCodeAt(0)+';');
const sum=(a,f)=>a.reduce((x,y)=>x+f(y),0);
const uuid=()=>crypto.randomUUID?crypto.randomUUID():'10000000-1000-4000-8000-100000000000'.replace(/[018]/g,c=>(+c^crypto.getRandomValues(new Uint8Array(1))[0]&15>>+c/4).toString(16));

/* dates are 'YYYY-MM-DD' in India time */
const isoDay=t=>new Date(t).toLocaleDateString('en-CA',{timeZone:'Asia/Kolkata'});
const day=n=>{const d=new Date(isoDay(Date.now())+'T12:00:00Z');d.setUTCDate(d.getUTCDate()+n);return d.toISOString().slice(0,10)};
const fd=d=>new Date(d+'T12:00:00Z').toLocaleDateString('en-IN',{day:'numeric',month:'short',timeZone:'UTC'});
const dn=d=>d===day(0)?'today':d===day(1)?'tomorrow':d===day(-1)?'yesterday':'on '+fd(d);

/* a frame is written as "Round|3ft|w" (w = with mattress, m = without) */
const K=l=>l.f+'|'+l.s+'|'+(l.w?'w':'m');
const unK=(x,q)=>{const[f,s,k]=x.split('|');return{f,s,w:k==='w',q:+q||0}};
const nm=x=>{const[f,s,k]=x.split('|');return[`${f} ${s}`,k==='w'?'with mattress':'without mattress']};
const toItems=q=>Object.keys(q).filter(x=>+q[x]>0).map(x=>unK(x,q[x]));
const total=q=>sum(Object.values(q),x=>+x||0);
const words=items=>items.filter(i=>i.q>0).map(i=>`${i.q} ${nm(K(i)).join(' ')}`).join(', ');

/* order numbers */
const prog=(o,l)=>o.status==='accepted'&&!o.closed?l.q-l.ready-l.sent-l.recv:0;
const due=l=>l.q-l.recv-(RECEIVING?0:l.sent);
const isOpen=o=>!o.closed&&o.status!=='cancelled'&&o.lines.some(l=>due(l)>0);
const pend=o=>isOpen(o)?sum(o.lines,due):0;
const isLate=o=>isOpen(o)&&pend(o)>0&&(o.ready||o.due)&&(o.ready||o.due)<day(0);

/* what a vendor asked to change: "Round 3ft with mattress: 100 to 120" */
const changes=o=>o.lines.map(l=>{const n=o.change.find(i=>K(i)===K(l))?.q||0;return n===l.q?'':`${nm(K(l)).join(' ')}: ${l.q} to ${n}`}).filter(Boolean).join(', ');

/* a vendor's frames: c = in stock, n = still to come on accepted orders */
function avail(D,v){const a={},g=x=>a[x]=a[x]||{c:0,n:0};
  for(const o of D.orders)if(o.vendor===v&&o.status==='accepted'&&isOpen(o))for(const l of o.lines){const y=l.ready+prog(o,l);if(y){g(K(l)).c+=l.ready;g(K(l)).n+=y}}
  for(const s of D.stock)if(s.vendor===v)g(K(s)).c+=s.q;return a}
const spare=(D,v,x)=>D.stock.find(s=>s.vendor===v&&K(s)===x)?.q||0;

/* pieces of screen */
let calMonth=0;
function cal(sel,act,min=day(0)){const[y0,m0]=day(0).split('-').map(Number),b=new Date(Date.UTC(y0,m0-1+calMonth,1,12)),y=b.getUTCFullYear(),m=b.getUTCMonth(),n=new Date(Date.UTC(y,m+1,0)).getUTCDate();
  return`<div class="cal"><div class="h"><button class="btn" data-a="calm" data-n="-1" aria-label="Previous month" ${calMonth>0?'':'disabled'}>‹</button>${b.toLocaleDateString('en-IN',{month:'long',year:'numeric',timeZone:'UTC'})}<button class="btn" data-a="calm" data-n="1" aria-label="Next month">›</button></div><div class="g sm">${['M','T','W','T','F','S','S'].map(d=>`<span class="mut">${d}</span>`).join('')}${'<span></span>'.repeat((b.getUTCDay()+6)%7)}${Array.from({length:n},(_,i)=>{const t=new Date(Date.UTC(y,m,i+1,12)).toISOString().slice(0,10);return`<button data-a="${act}" data-t="${t}" ${t<min?'disabled':''} aria-pressed="${t===sel}">${i+1}</button>`}).join('')}</div></div>`}
const opts=(a,v)=>a.map(x=>`<option ${x===v?'selected':''}>${E(x)}</option>`).join('');
const frameSel=(D,y,attr)=>`<select aria-label="Frame" ${attr}="f">${opts(D.frames,y.f)}</select><select aria-label="Size" ${attr}="s">${opts(SIZES,y.s)}</select><select aria-label="Type" ${attr}="k"><option value="w" ${y.k==='w'?'selected':''}>With mattress</option><option value="m" ${y.k==='m'?'selected':''}>Without mattress</option></select>`;
const keyOf=y=>y.f+'|'+y.s+'|'+(y.f==='Metal'?'m':y.k);
const qtyRow=(x,sub,attr,v,o={})=>`<div class="row"><label for="${attr}-${x}"><b>${nm(x)[0]}</b> ${nm(x)[1]}${sub?`<br><span class="sm mut">${sub}</span>`:''}${o.msg||''}</label><input id="${attr}-${x}" type="number" inputmode="numeric" min="0" ${o.max!=null?`max="${o.max}"`:''} placeholder="${o.ph||0}" data-${attr}="${x}" value="${E(v??'')}"></div>`;

/* Loading a vehicle (used by vendors, and by staff on a vendor's behalf). L = {v,q,veh,oth,cid,rev,add,err,old} */
const newLoad=(v,q={})=>({v,q:{...q},veh:TRUCK,oth:'',cid:uuid(),rev:false,add:null,err:''});
const loadVeh=L=>L.veh==='o'?L.oth.trim().toUpperCase():L.veh;
function loadForm(D,L){const a=avail(D,L.v);if(L.old)for(const i of L.old.items){const x=K(i);(a[x]=a[x]||{c:0,n:0}).c+=i.sent;a[x].n+=i.sent}
  for(const x in L.q)a[x]=a[x]||{c:0,n:0};const ks=Object.keys(a).sort((x,y)=>a[y].c-a[x].c||a[y].n-a[x].n);
  if(L.rev){const early=[],extra=[];for(const x of ks){const c=+L.q[x]||0;if(!c)continue;const o=Math.min(c,a[x].n);if(c>Math.max(a[x].n,0))extra.push(`${c-a[x].n} ${nm(x).join(' ')}`);if(o>a[x].c)early.push(`${o-a[x].c} ${nm(x).join(' ')}`)}
    return`<div class="card"><h3>Check before you confirm</h3>${ks.filter(x=>+L.q[x]).map(x=>`<div class="row"><span><b>${nm(x)[0]}</b><br><span class="sm mut">${nm(x)[1]}</span></span><span class="n num">${+L.q[x]}</span></div>`).join('')}<p style="margin-top:10px"><b>${total(L.q)} pcs</b> in ${E(loadVeh(L))}</p>
    ${early.length?`<p class="sm mut" style="margin-top:6px">Not marked completed yet: ${early.join(', ')}. This will mark them completed.</p>`:''}${extra.length?`<p class="sm" style="margin-top:6px;color:var(--amb)">Extra, not on any order: ${extra.join(', ')}. They can still be sent.</p>`:''}${total(L.q)>BIG_LOAD?'<p class="bad" style="margin-top:8px">This is more than a usual load. Please check the numbers again.</p>':''}
    <button class="btn grn full" data-a="lsave">Yes, vehicle is loaded</button><button class="btn txt" data-a="lback">Go back and change</button></div>`}
  return`<div class="card"><h3>${L.old?`Change load ${L.old.code}`:'What is going in the vehicle?'}</h3><p class="sm mut">Enter what is loaded. It is deducted from stock.</p>
  ${ks.map(x=>qtyRow(x,a[x].c?`${a[x].c} in stock`:a[x].n?'In progress, not in stock yet':'Not on any order','lq',L.q[x])).join('')||'<p class="mut" style="padding:12px 0">No frames listed yet. Add the frames being loaded.</p>'}
  ${L.add?`<div class="xr">${frameSel(D,L.add,'data-ad')}<button class="btn" data-a="ladd">Add to list</button></div>`:'<button class="btn txt sm und" data-a="lmore">Add another frame</button>'}
  <p class="lab">Vehicle</p><div class="ch"><button class="btn" data-a="lveh" data-v="${TRUCK}" aria-pressed="${L.veh!=='o'}">${TRUCK}</button><button class="btn" data-a="lveh" data-v="o" aria-pressed="${L.veh==='o'}">Other</button></div>${L.veh==='o'?`<input id="oth" data-oth="1" value="${E(L.oth)}" maxlength="20" placeholder="Vehicle number" aria-label="Vehicle number" style="margin-top:8px">`:''}
  <p id="ltot" style="margin-top:14px;font-weight:700">${total(L.q)} pcs</p>${L.err?`<p class="bad" role="alert">${E(L.err)}</p>`:''}<button class="btn pri full" data-a="lcheck">Check load</button>${L.old?'<button class="btn full" data-a="ldrop">Vehicle did not leave, remove load</button>':''}<button class="btn txt" data-a="lquit">Cancel</button></div>`}
/* handlers common to both pages; S is the page's screen state, act() talks to the server */
const loadActs=(S,act,done)=>({
  lmore:()=>S.load.add={f:'Round',s:'3ft',k:'w'},ladd:()=>{const x=keyOf(S.load.add);S.load.q[x]=S.load.q[x]??'';S.load.add=null},
  lveh:d=>S.load.veh=d.v,lquit:()=>S.load=null,lback:()=>S.load.rev=false,
  lcheck:()=>{const L=S.load;L.err=!total(L.q)?'Enter at least one frame.':!loadVeh(L)?'Enter the vehicle number.':'';if(!L.err)L.rev=true},
  lsave:async()=>{const L=S.load;if(L.old){if(!await act('load_cancel',{id:L.old.id}))return;L.old=null}
    if(await act('load',{vendor:L.v,vehicle:loadVeh(L),client_id:L.cid,items:toItems(L.q)},'Load saved')){S.load=null;done()}},
  ldrop:async()=>{if(await act('load_cancel',{id:S.load.old.id},'Load removed'))S.load=null}});
const editLoad=t=>{const L=newLoad(t.vendor,Object.fromEntries(t.items.map(i=>[K(i),i.sent])));L.old=t;if(t.vehicle!==TRUCK){L.veh='o';L.oth=t.vehicle}return L};

/* page wiring: buttons carry data-a, inputs carry data-<name> */
let toastT;const toast=(m,err)=>{const t=$('#toast');t.textContent=m;t.className=err?'err':'';clearTimeout(toastT);toastT=setTimeout(()=>t.textContent='',err?6000:2500)};
function wire(A,draw,input){
  document.addEventListener('click',async e=>{const b=e.target.closest('[data-a]');if(!b||b.disabled||document.body.classList.contains('busy'))return;const f=b.dataset.a==='calm'?d=>calMonth=Math.max(0,calMonth+ +d.n):A[b.dataset.a];if(!f)return;await f(b.dataset);draw()});
  document.addEventListener('input',e=>input(e.target.dataset,e.target.value,e.target));
}
const loadInput=(S,d,v)=>{if(!S.load)return;if(d.lq){S.load.q[d.lq]=v;const t=$('#ltot');if(t)t.textContent=total(S.load.q)+' pcs'}if(d.ad&&S.load.add)S.load.add[d.ad]=v;if(d.oth)S.load.oth=v};
