# Clés publiques des actions signées

Clés publiques Ed25519 de la console up-console. `up-actions.sh` n'exécute une action que si sa signature
correspond à l'une d'elles : le nom du fichier (`<kid>.pub`) est l'identifiant `kid` de l'enveloppe.

La clé privée reste sur le serveur de la console (fichier monté dans le conteneur, voir `deploy/compose/up-console.yml`
du dépôt up-agent) ; elle n'est jamais dans ce dépôt.

Création d'une clé (sur le serveur de la console, en root) :

```bash
openssl genpkey -algorithm ed25519 -out /opt/up-console/up-actions-AAAA-MM.key
openssl pkey -in /opt/up-console/up-actions-AAAA-MM.key -pubout -out AAAA-MM.pub
chown 10001 /opt/up-console/up-actions-AAAA-MM.key && chmod 400 /opt/up-console/up-actions-AAAA-MM.key
```

Puis : ajouter `AAAA-MM.pub` ici, attendre que les serveurs l'aient reçue (mise à jour horaire des outils), et seulement
ensuite régler la console (`UP_CONSOLE_ACTIONS_KID=AAAA-MM`, `UP_CONSOLE_ACTIONS_KEY_PATH`).

Rotation : même démarche avec un nouveau nom ; retirer l'ancienne clé publique une fois la console passée à la nouvelle.
Clé compromise : retirer sa clé publique d'ici immédiatement.
