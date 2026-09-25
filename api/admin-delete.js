function json(res,status,body){res.status(status).setHeader('Content-Type','application/json');res.end(JSON.stringify(body))}
const URL=process.env.SUPABASE_URL;
const SECRET=process.env.SUPABASE_SECRET_KEY;
async function sb(path,options={}){
  const r=await fetch(`${URL}${path}`,{...options,headers:{apikey:SECRET,Authorization:`Bearer ${SECRET}`,'Content-Type':'application/json',...(options.headers||{})}});
  const t=await r.text();let d=null;try{d=t?JSON.parse(t):null}catch{}
  if(!r.ok)throw Error(d?.message||d?.error_description||t||`Supabase ${r.status}`);
  return d;
}
function uuid(v){return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(v)}
module.exports=async(req,res)=>{
  if(req.method!=='POST')return json(res,405,{ok:false,message:'Method not allowed.'});
  if(!URL||!SECRET)return json(res,500,{ok:false,message:'Admin service is not configured.'});
  try{
    const auth=String(req.headers.authorization||'');
    const token=auth.startsWith('Bearer ')?auth.slice(7):'';
    if(!token)return json(res,401,{ok:false,message:'Session administrateur requise.'});
    const me=await sb('/auth/v1/user',{headers:{Authorization:`Bearer ${token}`}});
    if(!me?.id)return json(res,401,{ok:false,message:'Session invalide.'});
    const mine=await sb(`/rest/v1/profiles?id=eq.${encodeURIComponent(me.id)}&select=id,role&limit=1`);
    if(!mine?.[0]||mine[0].role!=='admin')return json(res,403,{ok:false,message:'Accès administrateur requis.'});
    let body=typeof req.body==='object'&&req.body?req.body:JSON.parse(req.body||'{}');
    const target=String(body.target_user||'');
    if(!uuid(target)||target===me.id)return json(res,400,{ok:false,message:'Utilisateur invalide.'});
    const targetRows=await sb(`/rest/v1/profiles?id=eq.${encodeURIComponent(target)}&select=id,username&limit=1`);
    if(!targetRows?.length)return json(res,404,{ok:false,message:'Utilisateur introuvable.'});
    await sb(`/auth/v1/admin/users/${encodeURIComponent(target)}`,{method:'DELETE'});
    return json(res,200,{ok:true,deleted_user:target,username:targetRows[0].username});
  }catch(e){console.error(e);return json(res,500,{ok:false,message:'Suppression impossible.'})}
};
