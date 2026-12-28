# 0036 — Back office : rôle « lecteur », en lecture seule

- Date : 2026-12-28
- Statut : proposée ; migration `20261228000045_lecteur_back_office.sql` à appliquer à la main avant la fusion
- Complète l'ADR 0018 (phase 2 : plusieurs rôles)

## Contexte

L'accès au back office était complet ou inexistant. Il faut pouvoir montrer l'activité à une personne qui n'est pas administrateur, sans qu'elle puisse modifier, approuver ou envoyer quoi que ce soit.

## Décision

- **Un lecteur n'est pas membre de l'organisation Central.Parts.** Il est inscrit dans `back_office_readers`. `app.is_ops()` reste faux pour lui : la sécurité par ligne ne lui ouvre aucune table, et `app.require_admin()`, inchangée, lui refuse toutes les fonctions `admin_*` qui écrivent.
- **Même connexion** : lien envoyé par e-mail sur `/admin/`. WeChat reste la connexion des fournisseurs, sur `/depot/`.
- **Lectures ouvertes une par une** par `app.open_to_readers` : la fonction publique contrôle le rôle, puis filtre la réponse (`app.reader_filter`). Une fonction nouvelle ou réécrite est réservée aux administrateurs tant qu'elle n'y est pas passée.
- **Toujours masqués pour un lecteur** : acheteurs et plateformes clientes, coordonnées des personnes (fournisseurs compris), messages, notes internes, motifs et auteurs des décisions.
- **Prix** (nets, acheteurs, marges, chiffre d'affaires) : masqués par défaut, visibles si `see_prices` est vrai pour ce lecteur.
- **Fonction Edge `admin`** : toute requête autre que GET exige le rôle `admin`, avant la moindre action. Nécessaire parce que la demande de pièce dans WeChat et le dépôt d'un logo ne passaient que par une lecture SQL.
- La page cache les boutons et affiche « Lecture seule » : c'est du confort, pas la protection.

## Conséquences

- Ordre à respecter : migration, fusion (déploie la fonction et la page), puis seulement ajout du lecteur.
- `app.reader_filter` retire des champs par leur nom : un champ sensible ajouté à une lecture ouverte doit y être ajouté. `supabase/checks/39_lecteur_back_office.sql` pose des marqueurs dans ces champs et vérifie qu'aucun ne sort ; il teste aussi d'office le refus de toute nouvelle fonction `admin_*`.
- Pas d'écran pour ajouter ou retirer un lecteur : une commande SQL (`supabase/README.md`).
- Le back office reste en français, hors écran de connexion.
