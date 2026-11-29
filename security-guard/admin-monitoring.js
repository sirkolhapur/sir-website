'use strict';
(()=>{
const root=document.getElementById('gateMonitoring'), by=id=>document.getElementById(id);
let seq=0,offset=0,query=null,photoSeq=0,photoUrl=null,emergencySeq=0;
function closePhoto(){photoSeq++;by('gatePhoto').removeAttribute('src');by('gatePhotoPanel').hidden=true;by('gatePhotoStatus').textContent='';if(photoUrl){URL.revokeObjectURL(photoUrl);photoUrl=null;}}
by('gatePhotoBack').onclick=closePhoto;
async function viewPhoto(r){closePhoto();const ticket=photoSeq;by('gatePhotoPanel').hidden=false;by('gatePhotoStatus').textContent='Loading photograph…';try{const {data,error}=await supabaseClient.storage.from('gate-visitor-photos').download(r.photo_path);if(ticket!==photoSeq)return;if(error)throw error;if(!data||!['image/jpeg','image/png','image/webp'].includes(data.type))throw Error('Unsupported image');photoUrl=URL.createObjectURL(data);by('gatePhoto').src=photoUrl;by('gatePhotoStatus').textContent=r.full_name;}catch(e){if(ticket===photoSeq)by('gatePhotoStatus').textContent='Photo unavailable: '+e.message;}}
const clear=()=>{emergencySeq++;by('gateEmergencyPanel').hidden=true;by('gateEmergencyRows').replaceChildren();closePhoto();seq++;query=null;offset=0;by('gateRows').replaceChildren();by('gateCounts').textContent='—';by('gateStatus').textContent='';by('gatePrev').disabled=true;by('gateNext').disabled=true;};
const text=(tag,value)=>{const n=document.createElement(tag);n.textContent=String(value??'—');return n;};
async function load(reset){
 if(reset){clear();query={p_branch_id:by('gateBranch').value,p_date:by('gateDate').value||null};}
 if(!query||!query.p_branch_id)return;
 closePhoto();const ticket=++seq;by('gateStatus').textContent='Loading…';by('gateRows').replaceChildren();by('gateCounts').textContent='—';by('gatePrev').disabled=true;by('gateNext').disabled=true;
 try{
 const {data,error}=await supabaseClient.rpc('sir_admin_gate_monitor',{...query,p_limit:100,p_offset:offset});
 if(ticket!==seq)return;if(error)throw error;
 const c=data.occupancy_now;by('gateCounts').textContent='Students: '+c.students_inside+' | Staff: '+c.staff_inside+' | Visitors: '+c.visitors_inside;
 for(const r of data.records){const tr=text('tr','');for(const v of [r.full_name,r.visitor_category||r.person_type,r.action,new Date(r.activity_at).toLocaleString('en-IN',{timeZone:'Asia/Kolkata'}),r.purpose])tr.append(text('td',v));const td=text('td',r.person_type==='visitor'?'Not captured':'—');if(r.person_type==='visitor'&&r.photo_path){td.textContent='';const b=text('button','View Photo');b.type='button';b.className='secondary-btn';b.onclick=()=>viewPhoto(r);td.append(b);}tr.append(td);by('gateRows').append(tr);}
 by('gateStatus').textContent=data.records.length?'Register: '+data.register_date+' · '+(offset+1)+'–'+(offset+data.records.length):'No activity for selected date.';
 by('gatePrev').disabled=offset===0;by('gateNext').disabled=data.records.length<100;
 }catch(e){if(ticket===seq)by('gateStatus').textContent='Gate data unavailable: '+e.message;}
}
async function open(){clear();const ticket=seq;by('gateBranch').replaceChildren();try{const {data,error}=await supabaseClient.from('organization_branches').select('id,name').order('name');if(ticket!==seq)return;if(error)throw error;for(const b of data){const o=text('option',b.name);o.value=b.id;by('gateBranch').append(o);}if(data.length)await load(true);else by('gateStatus').textContent='No branches available.';}catch(e){if(ticket===seq)by('gateStatus').textContent=e.message;}}
document.querySelector('[data-section="gateMonitoring"]').addEventListener('click',open);
document.querySelectorAll('.nav-btn:not([data-section="gateMonitoring"])').forEach(b=>b.addEventListener('click',clear));
by('gateLoad').onclick=()=>load(true);by('gatePrev').onclick=()=>{offset=Math.max(0,offset-100);load(false);};by('gateNext').onclick=()=>{offset+=100;load(false);};
by('gateBranch').onchange=clear;by('gateDate').onchange=clear;
by('gateEmergencyBack').onclick=()=>{emergencySeq++;by('gateEmergencyPanel').hidden=true;by('gateEmergencyRows').replaceChildren();};
by('gateEmergencyOpen').onclick=async()=>{const branch=by('gateBranch').value;if(!branch)return;const ticket=++emergencySeq;const out=by('gateEmergencyRows');out.replaceChildren(text('p','Loading…'));by('gateEmergencyPanel').hidden=false;try{const {data,error}=await supabaseClient.rpc('sir_admin_gate_emergency_register',{p_branch_id:branch});if(ticket!==emergencySeq)return;if(error)throw error;out.replaceChildren(text('p','Snapshot: '+new Date(data.generated_at).toLocaleString('en-IN',{timeZone:'Asia/Kolkata'})));for(const type of ['student','staff','visitor']){const rows=data.records.filter(r=>r.person_type===type);out.append(text('h4',type.toUpperCase()+' · '+rows.length));for(const r of rows)out.append(text('p',[r.full_name,r.identification_number,new Date(r.entry_at).toLocaleString('en-IN',{timeZone:'Asia/Kolkata'})].filter(Boolean).join(' · ')));}}catch(e){if(ticket===emergencySeq)out.replaceChildren(text('p','Emergency register unavailable: '+e.message));}};
by('gateBack').onclick=()=>document.querySelector('[data-section="overview"]').click();
supabaseClient.auth.onAuthStateChange((event)=>{if(event==='SIGNED_OUT'||event==='SIGNED_IN')clear();});
})();
