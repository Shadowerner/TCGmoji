const crypto = require('crypto');
const SUPABASE_URL = process.env.SUPABASE_URL;
const SUPABASE_SECRET_KEY = process.env.SUPABASE_SECRET_KEY;
const IP_HASH_SECRET = process.env.IP_HASH_SECRET;
function json(res,status,body){res.status(status).setHeader('Content-Type','application/json');res.end(JSON.stringify(body))}
function getIp(req){const x=req.headers['x-forwarded-for'];if(x)return String(x).split(',')[0].trim();return String(req.headers['x-real-ip']||req.socket?.remoteAddress||'unknown').trim()}
function hashIp(ip){return crypto.createHmac('sha256',IP_HASH_SECRET).update(ip).digest('hex')}
async function sb(path,options={}){const r=await fetch(`${SUPABASE_URL}${path}`,{...options,headers:{apikey:SUPABASE_SECRET_KEY,Authorization:`Bearer ${SUPABASE_SECRET_KEY}`,'Content-Type':'application/json',...(options.headers||{})}});const t=await r.text();let d=null;try{d=t?JSON.parse(t):null}catch{}if(!r.ok)throw Error(d?.message||d?.error_description||t||`Supabase ${r.status}`);return d}
module.exports=async(req,res)=>{
 if(req.method!=='POST')return json(res,405,{ok:false,message:'Method not allowed.'});
 if(!SUPABASE_URL||!SUPABASE_SECRET_KEY||!IP_HASH_SECRET)return json(res,500,{ok:false,service_error:true,message:'Ban service is not configured.'});
 try{
  const token=String(req.headers.authorization||'').startsWith('Bearer ')?String(req.headers.authorization).slice(7):'';
  const ipHash=hashIp(getIp(req));
  let user=null,profile=null;
  if(token){
    user=await sb('/auth/v1/user',{headers:{Authorization:`Bearer ${token}`}});
    if(user?.id){
      const uid0=encodeURIComponent(user.id);
      const profiles=await sb(`/rest/v1/profiles?id=eq.${uid0}&select=id,banned,ban_number,role&limit=1`);
      profile=profiles?.[0]||null;
    }
  }
  // Un administrateur est toujours autorisé à entrer, même si son IP est bannie.
  if(profile?.role==='admin')return json(res,200,{ok:true,banned:false,admin:true});
  const ipBans=await sb(`/rest/v1/banned_ips?ip_hash=eq.${encodeURIComponent(ipHash)}&select=ban_number&order=ban_number.desc&limit=1`);
  if(Array.isArray(ipBans)&&ipBans.length)return json(res,200,{ok:true,banned:true,ban_number:ipBans[0].ban_number});
  if(!token)return json(res,200,{ok:true,banned:false});
  if(!user?.id)return json(res,200,{ok:true,banned:false});
  const uid=encodeURIComponent(user.id);
  await sb(`/rest/v1/player_ips?on_conflict=user_id`,{method:'POST',headers:{Prefer:'resolution=merge-duplicates,return=minimal'},body:JSON.stringify({user_id:user.id,ip_hash:ipHash,last_seen_at:new Date().toISOString()})});
  if(profile?.banned){const bans=await sb(`/rest/v1/banned_ips?user_id=eq.${uid}&select=ban_number&order=ban_number.desc&limit=1`);return json(res,200,{ok:true,banned:true,ban_number:profile.ban_number??bans?.[0]?.ban_number??null})}
  return json(res,200,{ok:true,banned:false});
 }catch(e){console.error(e);return json(res,200,{ok:true,banned:false})}
};
