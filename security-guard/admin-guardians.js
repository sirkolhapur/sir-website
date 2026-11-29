'use strict';
(()=>{
const by=id=>document.getElementById(id);
let seq=0,student=null,busy=false;
function clear(){seq++;student=null;by('guardianRoll').value='';by('guardianName').value='';by('guardianRelation').value='';by('guardianList').replaceChildren();by('guardianStatus').textContent='';by('guardianAdd').hidden=true;}
function el(tag,value){const n=document.createElement(tag);n.textContent=value;return n;}
async function run(fn){if(busy)return;busy=true;const t=seq;try{await fn(t);}catch(e){if(t===seq)by('guardianStatus').textContent=e.message;}finally{busy=false;}}
async function list(t,args={}){const {data,error}=await supabaseClient.rpc('sir_admin_gate_guardians',{p_student_id:student,...args});if(t!==seq)return;if(error)throw error;const root=by('guardianList');root.replaceChildren();for(const g of data){const line=el('div',g.full_name+' · '+g.relationship+' · '+(g.is_active?'Active':'Inactive'));if(g.is_active){const b=el('button','Deactivate');b.type='button';b.className='secondary-btn';b.onclick=()=>run(async k=>{if(confirm('Deactivate this guardian?'))await list(k,{p_disable_id:g.id});});line.append(b);}root.append(line);}if(!data.length)root.append(el('p','No authorized guardians.'));}
by('guardianSearch').onsubmit=e=>{e.preventDefault();run(async t=>{student=null;by('guardianAdd').hidden=true;by('guardianList').replaceChildren();const {data,error}=await supabaseClient.from('students').select('id,full_name,student_uid').eq('student_uid',by('guardianRoll').value.trim()).limit(2);if(t!==seq)return;if(error)throw error;if(data.length!==1)throw Error('Enter an exact unique student roll number.');student=data[0].id;by('guardianStatus').textContent=data[0].full_name+' · '+data[0].student_uid;await list(t);if(t===seq)by('guardianAdd').hidden=false;});};
by('guardianRoll').oninput=()=>{seq++;student=null;by('guardianAdd').hidden=true;by('guardianList').replaceChildren();by('guardianStatus').textContent='';};
by('guardianAdd').onsubmit=e=>{e.preventDefault();run(async t=>{if(!student)return;if(!confirm('Confirm this guardian is authorized by the parent or administration?'))return;await list(t,{p_name:by('guardianName').value,p_relationship:by('guardianRelation').value});if(t===seq){by('guardianName').value='';by('guardianRelation').value='';}});};
by('guardianBack').onclick=()=>{clear();by('guardianPanel').hidden=true;};
by('guardianOpen').onclick=()=>{clear();by('guardianPanel').hidden=false;};
document.querySelectorAll('.nav-btn').forEach(b=>b.addEventListener('click',()=>{clear();by('guardianPanel').hidden=true;}));
supabaseClient.auth.onAuthStateChange(e=>{if(e==='SIGNED_OUT'||e==='SIGNED_IN'){clear();by('guardianPanel').hidden=true;}});
})();
