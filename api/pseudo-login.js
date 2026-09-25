function json(res,status,body){res.status(status).setHeader('Content-Type','application/json');res.end(JSON.stringify(body))}
const URL=process.env.SUPABASE_URL;
const SECRET=process.env.SUPABASE_SECRET_KEY;
const PUBLIC=process.env.SUPABASE_PUBLISHABLE_KEY;
async function sb(path,options={}){
  const r=await fetch(`${URL}${path}`,{...options,headers:{apikey:SECRET,Authorization:`Bearer ${SECRET}`,'Content-Type':'application/json',...(options.headers||{})}});
  const t=await r.text();let d=null;try{d=t?JSON.parse(t):null}catch{}
  if(!r.ok)throw Error(d?.message||d?.error_description||t||`Supabase ${r.status}`);
  return d;
}
module.exports=async(req,res)=>{
  if(req.method!=='POST')return json(res,405,{ok:false,message:'Method not allowed.'});
  if(!URL||!SECRET||!PUBLIC)return json(res,500,{ok:false,message:'Login service is not configured.'});
  try{
    const body=typeof req.body==='object'&&req.body?req.body:JSON.parse(req.body||'{}');
    const username=String(body.username||'').trim();
    const password=String(body.password||'');
    if(!/^[\\p{L}\\p{N}_-]{3,20}$/u.test(username)||password.length<6)return json(res,400,{ok:false,message:'Pseudo ou mot de passe incorrect.'});
    const found=await sb('/rest/v1/rpc/username_login_email',{method:'POST',body:JSON.stringify({p_username:username})});
    if(!found?.ok||!found.email)return json(res,400,{ok:false,message:'Pseudo ou mot de passe incorrect.'});
    const r=await fetch(`${URL}/auth/v1/token?grant_type=password`,{method:'POST',headers:{apikey:PUBLIC,'Content-Type':'application/json'},body:JSON.stringify({email:found.email,password})});
    const t=await r.text();let d=null;try{d=t?JSON.parse(t):null}catch{}
    if(!r.ok||!d?.access_token)return json(res,401,{ok:false,message:'Pseudo ou mot de passe incorrect.'});
    return json(res,200,{ok:true,session:{access_token:d.access_token,refresh_token:d.refresh_token,expires_in:d.expires_in,expires_at:d.expires_at,token_type:d.token_type,user:d.user||null}});
  }catch(e){console.error(e);return json(res,500,{ok:false,message:'Connexion momentanément indisponible.'})}
};
