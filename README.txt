TCGmoji — correctif login par pseudo + suppression admin + bannissement IP

1. Déployez tout le contenu de ce dossier sur Vercel.
2. Le fichier index.html est la version protégée avec :
   - connexion avec pseudo OU e-mail + mot de passe ;
   - suppression définitive d'un compte depuis l'admin ;
   - bannissement compte + dernière IP connue ;
   - écran de bannissement permanent avec BAN-N.

Variables Vercel à définir :
   SUPABASE_URL = URL du projet Supabase
   SUPABASE_SECRET_KEY = clé Secret Supabase (sb_secret_...)
   SUPABASE_PUBLISHABLE_KEY = clé Publishable Supabase (sb_publishable_...)
   IP_HASH_SECRET = longue chaîne aléatoire secrète (32+ caractères)

IMPORTANT : la clé Secret ne doit JAMAIS être mise dans le HTML.

3. Dans Supabase SQL Editor, exécutez TCGmoji-Supabase-final-secure.sql si ce n'est pas déjà fait.
4. Redéployez Vercel.

Le login par pseudo passe par /api/pseudo-login : le serveur retrouve l'e-mail lié au pseudo,
puis demande à Supabase Auth de vérifier le mot de passe. Le navigateur ne reçoit jamais l'e-mail
uniquement parce qu'un pseudo est recherché.

La suppression admin passe par /api/admin-delete : le serveur vérifie le JWT de l'admin,
contrôle le rôle admin côté Supabase, puis utilise la clé Secret pour supprimer l'utilisateur Auth.
