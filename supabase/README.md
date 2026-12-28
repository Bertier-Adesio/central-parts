# Base de données (Supabase)

Schéma PostgreSQL de Central.Parts, tiré de la maquette vivante (`site/app/`). Choix d'hébergement : [ADR 0008](../docs/decisions/0008-hebergement-stockage.md).

```
supabase/
├── migrations/   schéma versionné (tables, contraintes, RLS, vues anonymisées), à appliquer dans l'ordre
├── wechat/       menu du compte de service WeChat (publié par l'API)
├── functions/    fonctions Edge (import-stock : fichier déposé → lots ; depot : connexion, inscription et dépôt ; wechat-events : messages WeChat ; search : recherche publique ; order : demandes d'achat ; admin : back office)
├── reference.sql données de référence (devises, niveaux de test, opérateur) : sur tout projet, après les migrations
├── seed.sql      données fictives de la maquette, pour un projet de démonstration uniquement
└── checks/       contrôles sur un PostgreSQL local (simulation minimale de Supabase, RLS, intégrité)
```

## Ce que contient le schéma

- **Organisations** (acheteur, vendeur, laboratoire, banque, opérateur) avec alias, devise, KYB ; coordonnées bancaires à part ; abonnements. Un utilisateur Supabase Auth est rattaché à une organisation par `members`.
- **Inventory** : offre agrégée, nomenclatures, commandes.
- **Opportunity** : lots (questionnaire et pièces en JSON, paliers de prix), connecteurs aux API produit des brokers et leur journal d'appels, canaux de notification, webhooks, clés d'API (empreinte seule), demandes, vendeurs consultés, enchères, offres.
- **Transactions** : lot figé à l'acceptation, statuts de la maquette, historique, dossiers de laboratoire, litiges.
- **Argent** : ordres de paiement et leurs lignes, double validation par deux opérateurs distincts, registre du compte dédié par devise (EUR, USD, CNH, HKD, GBP, JPY).

Règles appliquées par la base :

- les utilisateurs connectés **lisent** seulement ce qui concerne leur organisation ; ils **n'écrivent rien** : toutes les écritures passent par l'API métier (clé `service_role`, côté serveur) ;
- rien n'est accessible sans connexion (rôle `anon`) ;
- un acheteur voit le vendeur par son alias, sans son prix net ; un vendeur voit l'acheteur par son alias, avec la seule zone de livraison ; le laboratoire ne voit ni l'un ni l'autre, ni les prix ;
- registre du compte dédié, historique des transactions et journal en ajout seul ;
- un ordre de paiement ne passe « approuvé » qu'avec deux validations d'opérateurs distincts ;
- `app.is_verified(org)` : KYB validé et abonnement en cours (bac à sable exempté).

## Appliquer sur le projet dev

Projet : `https://tuhbzziqyisdnqzfvtkh.supabase.co`.

**Par l'éditeur SQL** (le plus simple) : dans le tableau de bord, *SQL Editor* > *New query*, coller et exécuter chaque fichier de `migrations/` dans l'ordre (`20261011000001_schema.sql`, `20261011000002_cnh_compte_dedie.sql`, `20261030000003_depot_stock_fichiers.sql`, `20261030000004_depot_wechat.sql`, `20261030000005_ignore_fichiers_caches.sql`, `20261030000006_depot_qr_wechat.sql`, puis `20261031000007_inscription_fournisseurs.sql`, `20261031000008_recherche_publique.sql`, `20261031000009_demandes_achat.sql`, `20261101000010_marges_par_vendeur.sql`, `20261101000011_messages_wechat.sql`, `20261102000012_listes_vendeurs.sql`, `20261102000013_inscription_hors_chine.sql`) ; puis `reference.sql` (devises, niveaux de test). Si le schéma initial est déjà appliqué, n'exécuter que les migrations suivantes ; chaque migration ne s'exécute qu'une fois. `seed.sql` (sociétés et lots fictifs) seulement sur un projet de démonstration, jamais sur un projet qui reçoit de vraies données.

**Par la CLI Supabase** :

```bash
supabase login
supabase init                       # une fois, crée supabase/config.toml
supabase link --project-ref tuhbzziqyisdnqzfvtkh
supabase db push                    # applique les migrations
psql "$SUPABASE_DB_URL" -f supabase/seed.sql   # dev uniquement
```

Pour les comptes de test : les créer dans *Authentication* > *Users*, puis les rattacher à une organisation fictive (exemple en fin de `seed.sql`).

## Dépôt des fichiers de stock

Un fournisseur sans API (ADR 0010) dépose ses fichiers CSV, XLS ou XLSX ; ils deviennent des lots, interrogeables par l'API.

1. **Une fois** : appliquer la migration `20261030000003`, puis déployer la fonction et la brancher.
   ```bash
   supabase functions deploy import-stock
   ```
   Dans le tableau de bord, *Database* > *Webhooks* : un webhook sur la table `stock_imports`, événement *Insert*, qui appelle la fonction Edge `import-stock` (méthode POST).
2. **Créer la société du fournisseur** (éditeur SQL), une fois son KYB fait. Exemple, avec des valeurs à adapter :
   ```sql
   insert into public.organizations (type, name, alias, city, country, currency, lang, profile, kyb)
   values ('seller', 'Nom de la société', 'V-5', 'Shenzhen', 'CN', 'USD', 'zh', 'Broker', 'validated')
   returning id;   -- par exemple ORG-0100 : c'est le nom de son dossier
   insert into public.subscriptions (org_id, plan, until) values ('ORG-0100', 'Vendeur Opportunity', current_date + 365);
   ```
3. **Déposer un fichier** dans *Storage* > `stock-imports` > dossier `ORG-0100/`. Donner un nouveau nom à chaque dépôt (la date dans le nom) ; un nom qui contient « complet » remplace tout le stock précédent de la société.
4. **Suivre l'import** : table `stock_imports` (statut, compteurs, `report` avec les lignes rejetées et les doublons possibles). En cas d'échec, corriger le fichier et le déposer sous un nouveau nom.
5. **Interroger le stock** (utilisateur connecté) :
   ```bash
   curl -X POST "$SUPABASE_URL/rest/v1/rpc/search_stock" \
     -H "apikey: $SUPABASE_ANON_KEY" -H "Authorization: Bearer <jeton de l'utilisateur>" \
     -H "Content-Type: application/json" -d '{"q": "XC2S50"}'
   ```

### Inscription des fournisseurs et validation dans WeChat (ADR 0012)

1. **Migration** `20261031000007_inscription_fournisseurs.sql`, puis déployer les deux fonctions (`depot`, `wechat-events`).
2. **Déclarer les opérateurs** : leur compte WeChat doit d'abord être connu (connexion à la page de dépôt, ou rattachement à une société). Par exemple, pour le contact rattaché à la société de test :
   ```sql
   insert into public.operators (openid, label)
   select openid, 'Bertier' from public.wechat_identities where org_id = 'ORG-0100' and role = 'admin';
   ```
3. **Messages des contacts** (migration `20261101000011_messages_wechat.sql`) : tout message écrit au compte de service par un contact (texte, image, voix) est gardé dans `wechat_messages` et transféré aux opérateurs, en anglais, avec son numéro ; l'opérateur répond par `reply 123 texte` (ou `回复 123 texte`) ; le contact reçoit le texte tel quel, précédé de l'en-tête bilingue « Central.Parts 回复 · Reply from Central.Parts: ». WeChat ne délivre la réponse qu'à un contact qui a écrit dans les 48 dernières heures.
4. **Valider dans WeChat** : envoyer au compte de service `待审核`, `通过 ORG-0123` ou `拒绝 ORG-0123 motif`, ou leurs équivalents anglais `pending`, `approve ORG-0123`, `reject ORG-0123 motif` ; `链接` ou `link` donne un lien de connexion personnel. Tout autre message d'un opérateur (par exemple `help`) renvoie la liste des commandes. **Langue** : tout ce que le robot adresse à un opérateur (table `operators`) est en anglais seul, y compris le lien de connexion du menu, la réponse au scan du QR code, l'accueil et l'accusé de réception ; les fournisseurs et inconnus reçoivent le chinois avec l'anglais. Textes : `functions/_shared/robot-texts.js`. Équivalent dans l'éditeur SQL : `select public.approve_supplier('ORG-0123');`.

4. **Sociétés de Hong Kong et d'autres pays** (migration `20261102000013_inscription_hors_chine.sql`) : le formulaire demande le pays / région d'immatriculation (Chine continentale, Hong Kong, autre). Chine continentale : 统一社会信用代码 de 18 caractères, contrôle inchangé ; Hong Kong ou autre : numéro libre de 5 à 30 caractères (lettres, chiffres, tirets, espaces, barres obliques), vérifié par l'opérateur avant d'approuver. Le pays d'une société « autre » reste vide : le compléter avant d'approuver (`update public.organizations set country = 'SG' where id = 'ORG-…'`). La fiche envoyée aux opérateurs indique « Credit code (Mainland China) » ou « Registration no. (Hong Kong / other country) ». Indépendante de la migration 012 (listes des vendeurs) : les deux s'appliquent dans n'importe quel ordre.

### Recherche publique du catalogue (ADR 0013)

Page `https://central.parts/recherche/` (FR, EN, 中文), fonction Edge `search`.

1. **Migration** `20261031000008_recherche_publique.sql`, puis :
   ```bash
   supabase functions deploy search --project-ref tuhbzziqyisdnqzfvtkh --use-api --no-verify-jwt
   ```
2. **Marges** (migration `20261101000010_marges_par_vendeur.sql`, `20261101000011_messages_wechat.sql`) : une marge par catégorie de source, et, si besoin, une marge propre à un vendeur, qui remplace celle de sa catégorie. Sans marge, le prix est affiché « sur demande ». Les taux ne sont jamais dans ce dépôt public ; l'opérateur les saisit dans l'éditeur SQL :
   ```sql
   -- Par catégorie
   insert into app.price_rules (category, margin_pct) values ('manufacturer', <taux>), ('distributor', <taux>), ('broker', <taux>), ('surplus', <taux>)
   on conflict (category) do update set margin_pct = excluded.margin_pct, updated_at = now();
   -- Par vendeur (remplace la catégorie)
   insert into app.seller_margins (org_id, margin_pct) values ('ORG-0123', <taux>)
   on conflict (org_id) do update set margin_pct = excluded.margin_pct, updated_at = now();
   -- Revenir à la marge de la catégorie
   delete from app.seller_margins where org_id = 'ORG-0123';
   ```
3. **Vérifier** : `curl "https://tuhbzziqyisdnqzfvtkh.supabase.co/functions/v1/search?q=NE555&cur=EUR"`. Seuls les fournisseurs validés apparaissent ; 30 recherches par minute et par adresse.

### Demandes d'achat des visiteurs (ADR 0014)

1. **Migration** `20261031000009_demandes_achat.sql`, puis :
   ```bash
   supabase functions deploy order --project-ref tuhbzziqyisdnqzfvtkh --use-api --no-verify-jwt
   ```
   Redéployer aussi `depot` et `wechat-events`.
2. **Suivre dans WeChat** (opérateur) : `询单 PR-0001` (`request`) affiche la fiche, `发票 PR-0001` (`proforma`, proforma envoyée), `收款 PR-0001` (`paid`, virement reçu), `发货 PR-0001` (`shipped`, expédiée), `取消 PR-0001` (`cancel`, annulée). Le fournisseur répond `确认 PR-0001` (`confirm`) ou `无货 PR-0001` (`unavailable`), ou sur `/depot/`.
3. **Équivalent SQL** : `select public.request_for_operator('PR-0001');`, `select public.operator_set_request_status('PR-0001', 'paid');`.
4. **Validation par l'administrateur (ADR 0026, migration `20261103000024_validation_demandes_achat.sql`, rejouable)** : une
   nouvelle demande arrive « à valider » ; le fournisseur ne la voit pas et n'est pas prévenu. Valider ou refuser dans le
   back office (`/admin/`, onglet « Demandes ») ou dans WeChat : `approve PR-0001` (le fournisseur est alors prévenu),
   `reject PR-0001 motif` (motif interne, jamais montré). Équivalent SQL :
   `select public.decide_purchase_request('PR-0001', true, 'admin:moi');`. Redéployer `order`, `admin`, `wechat-events`
   (automatique à la fusion).

### Panier des acheteurs (ADR 0028)

Migration `20261103000026_panier.sql` (rejouable), page `/panier/`. Un panier CART-… regroupe une demande PR-… par ligne ; chaque ligne se valide comme une demande seule (onglet « Demandes » du back office, bouton « Valider tout le panier », ou `approve PR-…` dans WeChat). Voir un panier : `select id, status, mpn, qty, seller_id from public.purchase_requests where cart_id = 'CART-0001';`.

### Prix publics en euros, taux de la BCE (ADR 0027)

Migration `20261103000025_prix_euros.sql` (rejouable). `/recherche/` et `/offres/` affichent les prix en euros, marge comprise. La fonction `rappels` (tâche planifiée horaire déjà en place) relit le fichier quotidien de la BCE quand les taux ont plus de 20 heures. Vérifier dans l'éditeur SQL :

```sql
select code, eur_rate, rate_at from public.currencies order by code;
```

Mise à jour à la main si besoin (unités pour 1 euro, comme la BCE) : `select public.set_eur_rates('{"USD": 1.087, "CNY": 7.81}', current_date);`.

### Validité des offres, reconfirmation et rappels (ADR 0025)

Migration `20261103000023_validite_vendeurs.sql` (rejouable), fonction `rappels`. Durée de validité : 14 jours pour un fabricant, 7 pour les autres vendeurs ; le vendeur reconfirme toutes ses offres d'un geste (bouton dans `/depot/` et `/depot/lien/`, ou « 确认库存 » au robot) ; rappels WeChat 48 heures avant l'échéance et le jour de l'expiration.

Gestes de l'opérateur, dans l'éditeur SQL :

```sql
-- Durée propre à un vendeur (1 à 90 jours) ; null pour revenir à la règle par type.
update public.organizations set offer_ttl_days = 30 where id = '<ORG-…>';
-- Valeurs par défaut.
update app.settings set value = '14', updated_at = now() where name = 'offer_ttl_days_manufacturer';
update app.settings set value = '7', updated_at = now() where name = 'offer_ttl_days';
-- État d'un vendeur, reconfirmations, rappels envoyés.
select public.seller_offer_status('<ORG-…>');
select * from public.stock_reconfirmations where org_id = '<ORG-…>' order by at desc;
select * from app.stock_reminders where org_id = '<ORG-…>' order by sent_at desc;
```

Tâche planifiée des rappels (une fois, après le déploiement de `rappels` ; extensions `pg_cron` et `pg_net` activées, voir `docs/route-rfq-mise-en-service.md`), en remplaçant `<RFQ_JOBS_SECRET>` par le secret de la route RFQ :

```sql
select cron.schedule('stock-reminders', '17 * * * *', $$
  select net.http_post(
    url := 'https://tuhbzziqyisdnqzfvtkh.supabase.co/functions/v1/rappels/tick',
    headers := '{"Content-Type": "application/json", "X-CP-Jobs-Secret": "<RFQ_JOBS_SECRET>"}'::jsonb,
    body := '{}'::jsonb)
$$);
```

Pour voir les rappels dus sans rien envoyer : `curl -s -X POST -H "X-CP-Jobs-Secret: $SECRET" "https://tuhbzziqyisdnqzfvtkh.supabase.co/functions/v1/rappels/tick?dry=1"`.

### Listes des vendeurs par lien personnel (ADR 0021)

Migration `20261102000012_listes_vendeurs.sql` (rejouable), fonctions `listes` (vendeur) et `offers` (acheteur), pages `/depot/lien/` et `/offres/`. Le vendeur charge sa liste sans connexion WeChat ; chaque dépôt remplace la précédente ; une offre non rechargée depuis 7 jours passe « à reconfirmer » et n'est plus montrée aux acheteurs.

Gestes de l'opérateur, dans l'éditeur SQL (remplacer les valeurs entre chevrons, ne jamais les committer) :

```sql
-- 1. Vendeur absent de la base (pas inscrit par WeChat) : le créer, puis l'approuver.
--    profile : Manufacturer, Distributor, Reseller ou Broker ; currency : USD, CNH ou EUR.
insert into public.organizations (type, name, alias, city, country, currency, lang, profile, kyb)
values ('seller', '<nom de la société>', 'tmp-' || gen_random_uuid(), '<ville>', 'HK', 'USD', 'en', 'Broker', 'pending')
returning id;
select public.approve_supplier('<ORG-…>', 'Bertier');      -- pseudonyme V-n et abonnement gratuit

-- 2. Créer le lien personnel : le résultat est le jeton, à coller après « #k= ».
select 'https://central.parts/depot/lien/#k=' || public.create_depot_link('<ORG-…>', 'electronica');

-- 3. Suivi : dépôts, offres en ligne et à reconfirmer.
select id, file_name, status, created, updated, rejected, withdrawn, received_at from public.stock_imports where org_id = '<ORG-…>' order by received_at desc;
select public.seller_offer_status('<ORG-…>');

-- 4. Révoquer les liens d'un vendeur (lien perdu ou transmis par erreur), puis en créer un nouveau.
select public.revoke_depot_links('<ORG-…>');

-- 5. Seuil d'expiration (7 jours par défaut).
update app.settings set value = '10', updated_at = now() where name = 'offer_ttl_days';
```

Le lien ne s'affiche qu'une fois : la base n'en garde que l'empreinte. L'envoyer au vendeur par un canal privé (e-mail, WeChat), jamais dans ce dépôt.

Si la migration `20261101000010_marges_par_vendeur.sql` est appliquée après celle-ci, rejouer `20261102000012_listes_vendeurs.sql` : sinon la recherche publique montrerait de nouveau les offres expirées.

### Dépôt par le fournisseur lui-même, connecté par QR code WeChat

Page : `https://central.parts/depot/` (ADR 0010). Le fournisseur scanne un QR code du compte de service avec WeChat.

1. **Migrations** `20261030000004` et `20261030000006`.
2. **Secrets et déploiement** (Terminal, jamais dans le dépôt). `WECHAT_TOKEN` est un mot de passe partagé avec la console WeChat :
   ```bash
   WECHAT_TOKEN=$(openssl rand -hex 16); echo "$WECHAT_TOKEN"
   supabase secrets set --project-ref tuhbzziqyisdnqzfvtkh WECHAT_APPID=… WECHAT_SECRET=… WECHAT_TOKEN=$WECHAT_TOKEN DEPOT_SECRET=$(openssl rand -hex 32)
   supabase functions deploy depot --project-ref tuhbzziqyisdnqzfvtkh --use-api --no-verify-jwt
   supabase functions deploy wechat-events --project-ref tuhbzziqyisdnqzfvtkh --use-api --no-verify-jwt
   ```
   `--no-verify-jwt` : la page n'a pas de compte Supabase et WeChat signe ses propres appels ; chaque fonction vérifie elle-même.
3. **Console WeChat** (developers.weixin.qq.com, compte de service) : *域名与消息推送配置* > *消息推送* > *启用* :
   - URL : `https://tuhbzziqyisdnqzfvtkh.supabase.co/functions/v1/wechat-events`
   - Token : la valeur de `WECHAT_TOKEN`
   - EncodingAESKey : *随机生成* ; 消息加解密方式 : *明文模式* ; 数据格式 : *XML*
   Une fois activé, les réponses automatiques et le menu de la console ne s'appliquent plus.
4. **Inviter chaque contact** (éditeur SQL), puis lui envoyer le lien sur WeChat :
   ```sql
   select 'https://central.parts/depot/?invite=' || public.create_depot_invite('ORG-0100', 'Prénom du contact');
   ```
   Le lien sert une fois, 14 jours ; ensuite le contact rouvre simplement `https://central.parts/depot/` et scanne.
5. **Message d'accueil et menu** : une fois le 消息推送 activé, les réponses automatiques et le menu de la console ne s'appliquent plus. Le message d'accueil (abonnement, scan d'un QR code du compte autre que celui du dépôt) est envoyé par `wechat-events`. Le menu est défini dans `wechat/menu.json` et publié par l'API WeChat, depuis le Terminal (le secret est saisi sans s'afficher) :
   ```bash
   read -s WS; TOKEN=$(curl -s -X POST https://api.weixin.qq.com/cgi-bin/stable_token -H "Content-Type: application/json" \
     -d "{\"grant_type\":\"client_credential\",\"appid\":\"wx90a9a7c046914f5e\",\"secret\":\"$WS\"}" | sed -E 's/.*"access_token":"([^"]+)".*/\1/'); unset WS
   curl -s -X POST "https://api.weixin.qq.com/cgi-bin/menu/create?access_token=$TOKEN" -H "Content-Type: application/json" --data-binary @supabase/wechat/menu.json; echo
   ```
   Réponse attendue : `{"errcode":0,"errmsg":"ok"}`. Le menu apparaît chez les abonnés après quelques minutes (se désabonner puis se réabonner pour le voir tout de suite).
   Le bouton « 供应商 › 上传库存 » est de type « click » (clé `DEPOT_LOGIN`) : WeChat prévient `wechat-events`, qui répond dans la conversation par un lien de connexion personnel (15 minutes) vers `/depot/`, pour tout le monde, inscrit ou non. Sur téléphone, c'est le moyen simple de se connecter : on ne peut pas scanner le QR code affiché sur son propre écran. Publier le menu **après** le déploiement de `wechat-events` qui gère ce clic : sinon le bouton ne répondrait rien. Sous « 供应商 », « 使用帮助 » ouvre le guide `https://central.parts/depot/aide/` et « 库存表模板 » sa section des modèles ; le robot répond aussi aux messages « help » ou « 帮助 » d'un fournisseur par les étapes de connexion et le lien du guide.
   **Menu anglais des opérateurs** (étiquette d'abonné « operators », menu personnalisé `wechat/menu-operators.json` ; WeChat ne permet plus un menu selon la langue) : boutons *Review › Pending companies / Purchase requests / Commands* (clés `OP_PENDING`, `OP_REQUESTS`, `OP_HELP`, même effet que `pending`, `requests` et `help`, ignorés pour un non-opérateur ; `requests` liste les 10 demandes d'achat en cours les plus récentes, ni expédiées, ni annulées, ni sans stock), *Supplier › Upload stock / Stock template*, *About › Website / Partner form*. Publier **après** le déploiement de `wechat-events` qui gère ces boutons, puis **à nouveau après chaque publication de `menu.json`** (`menu/create` efface les menus personnalisés). Le compte doit être certifié (认证). Dans l'éditeur SQL, `select string_agg(openid, E'\n') from public.operators;`, double-cliquer la case du résultat, tout copier, puis **taper au clavier** (et non copier-coller, qui remplacerait le presse-papiers) `pbpaste > ~/Downloads/operators.txt` : un fichier hors du dépôt, un openid par ligne. Contrôle : `grep -cE '^[A-Za-z0-9_-]{20,64}$' ~/Downloads/operators.txt` donne le nombre d'opérateurs. Pour l'AppSecret, lancer d'abord `read -s …`, puis seulement copier le secret et le coller. Ensuite :
   ```bash
   node tools/wechat-menu-operators.mjs                      # simulation : vérifie le menu, n'envoie rien
   read -s WECHAT_SECRET; export WECHAT_SECRET
   node tools/wechat-menu-operators.mjs --openids ~/Downloads/operators.txt --apply
   unset WECHAT_SECRET; rm ~/Downloads/operators.txt
   ```
   Le script crée l'étiquette si besoin, y met exactement les openid du fichier (et la retire aux autres), remplace le menu personnalisé de l'étiquette et vérifie par `menu/trymatch` ce que voit chaque opérateur ; il n'affiche ni le jeton ni un openid complet. À relancer quand un opérateur arrive ou part, et quand un opérateur s'est désabonné du compte : WeChat retire alors ses étiquettes, et il retrouve le menu chinois. Ne pas se désabonner pour « rafraîchir » le menu : fermer et rouvrir WeChat, puis attendre quelques minutes.
   La liste d'IP de l'API (微信开发者平台 › 服务号 › 基础信息 › API IP白名单) reste **vide** : vide, elle n'impose aucune restriction ; y mettre une seule adresse bloquerait `wechat-events` et les autres fonctions, hébergées chez Supabase avec des adresses qui changent.

   **Quand relancer le script, et pourquoi.** Le menu anglais repose sur deux listes, qui doivent contenir les mêmes personnes :
   - la table `operators` (Supabase) : le robot y reconnaît un opérateur, lui répond en anglais et accepte ses commandes ;
   - l'étiquette « operators » (WeChat) : elle décide du menu affiché (étiquette : menu anglais ; sinon : menu chinois).

   WeChat ne lit pas la base : c'est le script qui recopie la table vers l'étiquette et crée le menu anglais. Le relancer dès que les deux listes divergent, ou que WeChat efface quelque chose :
   1. **Un opérateur arrive** : ajouté à la table, il est reconnu tout de suite par le robot (messages en anglais, commandes), mais voit le menu chinois tant que le script ne lui a pas mis l'étiquette.
   2. **Un opérateur part** : retiré de la table, il est aussitôt traité comme un utilisateur ordinaire, mais garde l'étiquette et voit encore le menu anglais. Ses boutons *Pending companies*, *Purchase requests* et *Commands* ne répondent plus (le robot vérifie la table à chaque clic) : rien de sensible n'est exposé, mais le menu reste trompeur. Le script lui retire l'étiquette.
   3. **Un opérateur se désabonne du compte** : WeChat efface toutes ses étiquettes ; réabonné, il revient avec le menu chinois. La table n'a pas changé, le robot lui écrit toujours en anglais : seul le menu est perdu. Le script lui remet l'étiquette.
   4. **Le menu chinois `menu.json` est republié** (`menu/create`) : WeChat efface alors tous les menus personnalisés, et tout le monde, opérateurs compris, voit le menu chinois. Le script recrée le menu anglais (les étiquettes ne sont pas touchées).

   Pas besoin de le relancer après une fusion de PR, un redéploiement du robot, l'arrivée ou l'approbation de fournisseurs, ni pour fermer ou rouvrir WeChat ou changer de téléphone sans se désabonner. Réflexe : si un opérateur voit le menu chinois, vérifier qu'il est dans la table `operators`, puis relancer le script. Le relancer est sans risque : il remet les choses en ordre et termine par une ligne « menu anglais » par opérateur.
6. **Retirer l'accès** : `update public.wechat_identities set revoked_at = now() where org_id = 'ORG-0100';`

### Back office /admin/ (ADR 0018)

Administrateur = utilisateur Supabase Auth rattaché à l'organisation Central.Parts (type `ops`). Connexion par lien e-mail.
1. **Migration** `20261102000014_back_office.sql` (après `20261102000012` et `20261102000013`).
2. **Compte** : Authentication > Users > Add user (« Send invitation » ou « Create new user »), avec l'adresse de l'administrateur, puis :
   ```sql
   insert into public.members (user_id, org_id, display_name)
   values ((select id from auth.users where email = '<adresse>'), 'CP', '<nom>');
   ```
   (`CP` : identifiant de l'organisation de type `ops` ; à vérifier par `select id from public.organizations where type = 'ops';`.)
3. **Lien de retour** : Authentication > URL Configuration > Redirect URLs, ajouter `https://central.parts/admin/`.
4. **Fonction** : `tools/deploy-functions.sh admin` (ou automatiquement à la fusion). Elle utilise les secrets déjà définis (`WECHAT_APPID`, `WECHAT_SECRET`) pour prévenir le fournisseur, comme le robot.
5. **Retirer un administrateur** : `delete from public.members where user_id = (select id from auth.users where email = '<adresse>');`.
6. **Lecteur (lecture seule, ADR 0036)** : migration `20261228000045_lecteur_back_office.sql`, puis fonction `admin` déployée, puis seulement le compte. Même création dans Authentication > Users qu'au point 2, sans l'ajouter à `members` :
   ```sql
   insert into public.back_office_readers (user_id, display_name, see_prices)
   values ((select id from auth.users where email = '<adresse>'), '<nom>', false);
   ```
   `see_prices` : `true` pour montrer aussi les prix nets, les prix acheteurs et les marges. Retirer l'accès : `delete from public.back_office_readers where user_id = (select id from auth.users where email = '<adresse>');`.

Démonstration locale sans Supabase : `node tools/demo-admin.mjs`, puis ouvrir l'adresse affichée.

## Déployer les fonctions

Automatique : à chaque push sur `main` qui touche `supabase/functions/`, seules les fonctions touchées sont redéployées (ADR 0016, secret GitHub `SUPABASE_ACCESS_TOKEN`). À la main, depuis la racine du dépôt :
```bash
tools/deploy-functions.sh                 # toutes
tools/deploy-functions.sh depot search    # certaines
SUPABASE_PROJECT_REF=<projet de test> tools/deploy-functions.sh   # un autre projet
```
Le script porte les options de chaque fonction (`--no-verify-jwt` pour `admin`, `depot`, `order`, `search`, `wechat-events`). Les migrations ne sont jamais appliquées par le script ni par le workflow.

## Vérifier en local

```bash
tools/test-db.sh        # PostgreSQL local sur /var/tmp:54329 ; crée puis supprime la base cp_test
```

Le script applique une simulation minimale de Supabase (`checks/00_stub_supabase.sql` : rôles, `auth.users`, `auth.uid()`, stockage), les migrations, les données fictives, puis plus de 250 contrôles : droits d'accès et intégrité (`checks/01_rls.sql`), dépôt et transformation des fichiers de stock, API de recherche (`checks/02_import.sql`), invitations, rattachement WeChat et connexion par QR code (`checks/03_depot.sql`), inscription des fournisseurs et validation (`checks/04_inscription.sql`), recherche publique (`checks/05_recherche.sql`), demandes d'achat (`checks/06_achat.sql`), messages WeChat (`checks/07_messages.sql`), back office (`checks/10_back_office.sql`), import rapide et identifiants au-delà de 9999 (`checks/11_import_rapide.sql`), liens, fiches techniques et descriptions jamais publics (`checks/12_liens_descriptions.sql`), devise choisie au dépôt (`checks/13_devise_depot.sql`), prix 1KU public (`checks/14_prix_1ku.sql`), prix publics dans la devise du fournisseur (`checks/15_prix_devise_fournisseur.sql`). Ne jamais appliquer `checks/` sur un projet Supabase.

La lecture des fichiers (colonnes, séparateurs, prix, quantités), le jeton de session, les chemins de dépôt, la signature et les événements WeChat se testent sans base : `node tools/test-import.mjs`.

## Secrets

L'URL du projet n'est pas un secret. La clé `service_role`, le mot de passe de la base et la chaîne de connexion le sont : ils vivent dans le gestionnaire de secrets du serveur de l'API, jamais dans ce dépôt public, sur le site ou dans une conversation. Modèle de variables : [`../.env.example`](../.env.example).
