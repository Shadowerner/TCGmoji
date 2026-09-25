TCGmoji — configuration du bannissement IP

1. Placez le fichier HTML TCGmoji-protected.html à la racine du projet Vercel.
2. Placez api/access.js dans /api/access.js.
3. Ajoutez ces variables d'environnement Vercel :
   SUPABASE_URL = l'URL de votre projet Supabase
   SUPABASE_SERVICE_ROLE_KEY = la clé service_role de Supabase
   IP_HASH_SECRET = une longue chaîne aléatoire secrète (32+ caractères)

IMPORTANT : SUPABASE_SERVICE_ROLE_KEY ne doit JAMAIS être mise dans le HTML.

4. Dans Supabase SQL Editor, exécutez le fichier TCGmoji-Supabase-final-secure.sql.
5. Redéployez Vercel.

Le navigateur appelle /api/access. Le serveur Vercel récupère l'IP, la hache avec IP_HASH_SECRET,
contrôle l'IP et le compte, puis enregistre la dernière IP connue sans exposer l'IP au navigateur.
