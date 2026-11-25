<p align="center">
  <a href="README.md">English</a> · <b>Français</b>
</p>

<p align="center">
  <img src="assets/banner.fr.svg" alt="sfumato : efface ton empreinte sur GitHub" width="100%">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Elixir-1.20-4B275F?logo=elixir&logoColor=white" alt="Elixir 1.20">
  <img src="https://img.shields.io/badge/interface-terminal-2d2119" alt="Interface terminal">
  <img src="https://img.shields.io/badge/GitHub-REST%20%26%20GraphQL-181717?logo=github" alt="API GitHub">
</p>

<p align="center">
  <b>Audit et nettoyage de ton empreinte GitHub, depuis le terminal.</b><br>
  Retrouve les emails personnels laissés dans tes commits, puis les fait disparaître,<br>
  historique, pull requests et anciens commits compris.
</p>

---

## Pourquoi

Chaque commit porte l'adresse email de son auteur. Un `git config user.email` oublié
sur un ordinateur, et ton adresse personnelle ou professionnelle se retrouve, en clair,
dans l'historique de tes dépôts publics. N'importe qui peut la lire, et des robots la
récoltent pour le spam ou le phishing.

Activer « Keep my email addresses private » ne protège que les **prochains** commits.
Les anciens restent. Réécrire l'historique ne suffit pas non plus : GitHub continue de
servir les anciens commits dans les pull requests et par leur SHA.

**sfumato** va jusqu'au bout : il trouve chaque occurrence, puis corrige ce qui peut
l'être, dépôt par dépôt, avec une sauvegarde avant chaque modification.

> *Sfumato*, de l'italien *fumo* (« fumée ») : la technique de Léonard de Vinci où les
> contours s'estompent jusqu'à disparaître. C'est ce qu'on fait ici avec tes traces.

## Ce que sfumato trouve

| Source | Ce qui est vérifié |
| --- | --- |
| **Historique git complet** | Toutes les branches, tous les tags et les refs de PR de tes dépôts, de leurs wikis, de tes gists et des dépôts d'organisation où tu es admin. |
| **Recherche GitHub** | Tes commits partout sur GitHub (`author:`, `committer:`), y compris dans les dépôts des autres, plus une recherche par adresse pour chaque email rattaché à ton compte. |
| **Activité récente** | Les dépôts externes où tu as poussé récemment. |
| **Compte** | L'email public du profil et les emails des clés GPG publiques. |
| **Anciens commits** | Après une correction, les anciens SHA que GitHub sert encore. |

Chaque fuite est classée par gravité. Une adresse qui n'apparaît que dans des dépôts
privés est marquée **moins grave** : seuls tes collaborateurs la voient, tant que le
dépôt reste privé.

## Ce que sfumato corrige

<table>
<tr>
<td width="50%" valign="top">

### `c` Réécrire

Pour les dépôts que tu peux modifier :

1. sauvegarde complète (`clone --mirror`) ;
2. réécriture des commits concernés vers ton adresse `noreply` GitHub ;
3. push forcé des branches et des tags.

Rapide, mais les PR et les anciens SHA gardent l'ancienne adresse.

</td>
<td width="50%" valign="top">

### `r` Recréer

Pour effacer **vraiment** les traces :

1. sauvegarde complète (dépôt, PR, wiki) ;
2. l'ancien dépôt est renommé, un nouveau reçoit l'historique corrigé ;
3. migration des issues, PR, releases, labels, milestones, collaborateurs, équipes et wiki ;
4. suppression de l'ancien dépôt, puis vérification que les anciens SHA ont disparu.

</td>
</tr>
</table>

La touche `m` écrit aussi un **mailmap** pour `git filter-repo`, si tu préfères tout faire
toi-même.

## Garde-fous

Réécrire ou supprimer un dépôt n'est pas anodin. sfumato est conçu pour ne rien perdre.

- **Sauvegarde avant tout** dans `sfumato-backups/`, avec un manifeste qui permet de
  vérifier plus tard que les anciens commits ont disparu.
- **Confirmation explicite** : il faut taper ton pseudo pour lancer une correction.
- **Retour arrière automatique** : si le nouveau dépôt ne peut pas être poussé, il est
  supprimé et l'ancien reprend son nom.
- **Rien n'est supprimé si la migration est incomplète** : l'ancien dépôt est passé en
  privé et le rapport liste ce qui reste à faire.
- **Refus quand c'est inutile** : un fork, ou un dépôt public qui a des forks, garderait
  les anciens commits. sfumato le dit au lieu de faire semblant.
- **Personne n'est notifié par erreur** : l'écran de confirmation dit qui recevra des
  notifications (collaborateurs, watchers, issues ouvertes), et les `@mentions`
  recopiées dans les PR archivées et les releases sont neutralisées.
- **Rapport** en Markdown pour chaque dépôt recréé : chiffres de la migration, problèmes,
  réglages à refaire à la main (webhooks, secrets, protections de branches, Pages).

## Démarrage

Prérequis : [Elixir](https://elixir-lang.org/install.html) 1.20 et `git`. La
[CLI GitHub](https://cli.github.com/) (`gh`) est recommandée pour la connexion.

```sh
git clone https://github.com/0LrNx/sfumato.git
cd sfumato
mix deps.get
mix sfumato
```

Saisis ton pseudo GitHub, puis appuie sur Entrée.

**Connexion.** Sans jeton, l'API limite à 60 requêtes par heure et seuls les dépôts
publics sont visibles. Appuie sur `Tab` à l'accueil pour te connecter avec `gh`, ou
définis `GITHUB_TOKEN`. La recréation demande en plus le droit `delete_repo`, que
sfumato propose d'ajouter (`Tab` sur l'écran de confirmation) :

```sh
gh auth refresh --hostname github.com --scopes delete_repo
```

## Touches

| Écran | Touches |
| --- | --- |
| Accueil | `Entrée` scanner · `Tab` connexion GitHub · `Esc` quitter |
| Résultats | `↑` `↓` naviguer · `Entrée` voir les dépôts puis les commits · `o` ouvrir un commit dans le navigateur · `v` couverture du scan |
| Partout dans les résultats | `s` rescanner · `c` réécrire · `r` recréer · `m` mailmap · `Esc` retour · `q` quitter |
| Choix des dépôts | `Espace` cocher · `a` tout cocher ou décocher · `Entrée` continuer |
| Confirmation | `↑` `↓` faire défiler · taper ton pseudo puis `Entrée` |

## Fonctionnement

```mermaid
flowchart LR
    A[Scan] --> B[Historique git<br>branches, tags, PR]
    A --> C[Recherche GitHub<br>commits, emails]
    A --> D[Compte<br>profil, clés GPG]
    A --> E[Sauvegardes<br>anciens SHA]
    B & C & D & E --> F{Fuites<br>par gravité}
    F -->|c| G[Réécriture<br>+ push forcé]
    F -->|r| H[Recréation<br>+ migration]
    F -->|m| I[Mailmap]
    G & H --> J[(sfumato-backups/)]
```

Les sauvegardes servent aussi au scan suivant : sfumato y relit les anciens commits et
demande à GitHub s'il les sert encore.

## Limites

- Un dépôt qui appartient à quelqu'un d'autre ne peut être recréé que par son
  propriétaire. sfumato liste ces dépôts, avec la raison, dans « Non proposés ».
- Les étoiles et les watchers ne sont pas transférables lors d'une recréation.
- Les forks publics d'un dépôt gardent ses anciens commits. Il faut alors passer par le
  formulaire « Remove sensitive data » du support GitHub, avec les SHA listés par
  sfumato.
- Les copies déjà faites (clones, archives, caches tiers) échappent à tout outil.

## Données personnelles

Le mailmap (`mailmap-*.txt`) et les sauvegardes (`sfumato-backups/`) contiennent tes
adresses email. Ils sont ignorés par git ; ne les partage pas.

## Tests

```sh
mix test
```

Les tests utilisent de vrais dépôts git locaux et une fausse API GitHub : aucun appel
réseau, aucun dépôt réel modifié.

<p align="center">
  <img src="assets/logo.svg" alt="" width="72"><br>
  <sub><i>Ce qui s'estompe ne se voit plus.</i></sub>
</p>
