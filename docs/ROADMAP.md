# Pulse : feuille de route 2.x

Pulse 2.0.0 est la première version dont tout le code est celui de Pulse : CLI réécrite, cœur hérité de smctl repris et découpé, une seule lecture des capteurs pour tous les clients ([note de version](release-notes/2.0.0.md)). Ce document liste ce qui reste à faire et à vérifier à partir de là.

Il ne décrit pas le fonctionnement de Pulse. Le code est décrit dans [ARCHITECTURE](ARCHITECTURE.md), l'usage dans le [README](../README.md) et l'[aide](HELP.md). L'histoire jusqu'à la 1.3.0 est dans l'[ancienne feuille de route](archive/ROADMAP-1.x.md), le journal détaillé dans [PLAN.md](PLAN.md).

## Règles de ce document

- **Chaque point cite sa source** (issue, PR, entrée du PLAN, observation datée) et dit ce qui est vérifié, et comment, ou ce qui ne l'est pas.
- **Pas de description du code ni des commandes ici**, seulement des liens vers la doc qui les décrit : un fait écrit à deux endroits finit par être faux à l'un des deux.
- **Un point fait** est coché avec la PR qui l'a livré, puis retiré à la release suivante. La note de version en garde la trace.

## À vérifier à la sortie de la 2.0.0

- [ ] **Mise à jour de l'app, 1.3.0 → 2.0.0 par Homebrew** : le service doit redémarrer sur le nouveau `pulsed` sans nouvelle approbation. Non vérifiable avant la release : un build de développement ne propose jamais de mise à jour (constaté le 20/12/2026 sur le MacBook Pro M1 Pro, qui fait tourner un build de `dist/`).
- [ ] **Mise à jour de `pulse-cli` par Homebrew** : la prochaine commande `pulse` doit mettre à jour le daemon via `sudo` ([README, Updates](../README.md#updates)). Non vérifié.

## Ouvert

### Capteurs et ventilateurs

- [ ] **Capteurs `TC*` du M1 Pro.** Le MacBook Pro M1 Pro expose 12 capteurs `TC*` à côté de 14 `Tp*`, et les deux groupes sont libellés « CPU ». `pulse status` affiche deux lignes « CPU », le popover masque `TC` quand `Tp` existe (`displayGroups` dans `App/Sources/PulseUI/Model/PulseStore.swift`, choix noté dans le journal de [PLAN](PLAN.md#journal-de-réévaluation)). Ce que mesurent les `TC*` n'est documenté nulle part dans le dépôt. À faire : l'établir, puis donner à chaque groupe un libellé qui le distingue, et revoir le masquage dans le popover. Source : observation du 20/12/2026 (`pulse status --json` sur le MacBook).
- [ ] **Chemin `Ftst` des MacBook M3 et M4** : jamais testé sur du vrai matériel. Le [README](../README.md#help) demande un rapport `pulse doctor --test-fans` d'un tel Mac.
- [ ] **Mode « Stopped », essai prolongé** : valider les seuils de reprise (75 °C pour un capteur CPU ou GPU, 50 °C pour les autres) sur 10 à 15 min au repos. Noté ouvert le 26/11/2026 dans PLAN, puis ajouté à la campagne matérielle (test 12, Mac mini, `scripts/hardware-campaign.sh`). Aucun résultat de ce test n'est consigné dans PLAN.

### Batterie

- [ ] **macOS 27, sans limite réglée dans macOS** : quelle valeur `pulse battery` affiche dans ce cas. Le 20/12/2026, sur le MacBook Pro M1 Pro, il affichait `limit: none`. Qu'aucune limite n'était réglée dans Réglages Système à ce moment n'a pas été vérifié. Source : PLAN, journal 2.0.

### App

- [ ] **Comparer plusieurs courbes dans un même stress test, depuis l'app** ([issue #7](https://github.com/fstormacq/pulse/issues/7)). La CLI le fait déjà ([aide, Stress test](HELP.md#stress-test)).

## Risques

| Risque | Parade |
|---|---|
| Une mise à jour de macOS modifie le SMC. macOS 27 a déjà retiré le contrôle de la charge | Dégradation en lecture seule (la limite de macOS est affichée). Reprise ponctuelle des correctifs de smctl : dernier relevé dans [ARCHITECTURE](ARCHITECTURE.md#relationship-with-smctl) |
| Un futur macOS refuse une signature faite sans compte développeur Apple | Passage à un compte développeur ([CONTRIBUTING, Signing](../CONTRIBUTING.md#signing)) |
| La documentation dérive du code | Les règles ci-dessus, et la vérification **Docs** en CI (`make check-docs`) : commandes, options et liens. Elle ne vérifie pas le sens des phrases : chaque PR dit ce qui a été vérifié et comment |
