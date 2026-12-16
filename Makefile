# Envoyer un build. `make testflight` : Chimp Test (Beta, mainnet), le seul build de TestFlight. `make appstore` :
# Chimp Mainnet, le build soumis à la revue, au même MARKETING_VERSION que les Chimp Test testés. Chacun part d'un
# arbre propre sur `main`, passe la suite et le build optimisé, pousse `main` (Radicle, puis le miroir GitHub), archive
# et envoie à App Store Connect. Le numéro de build est posé à l'archivage (UTC `yyMMdd.HHmm`).
SHELL := /bin/bash
# Le rsync de Homebrew fait échouer l'export (« Copy failed ») : /usr/bin d'abord.
export PATH := /usr/bin:/bin:/usr/sbin:/sbin:$(PATH)

ARCHIVES := $(HOME)/Library/Developer/Xcode/Archives/$(shell date +%Y-%m-%d)
REVISION := $(shell git rev-parse --short HEAD)

.PHONY: test release-tests prune main push testflight appstore

test:
	scripts/test.sh

release-tests:
	CHIMP_CONFIGURATION=ReleaseTests scripts/test.sh

# Ce que Xcode ne nettoie jamais. Un seul simulateur, celui de scripts/test.sh : les autres (hors démarrés) partent,
# comme ceux d'un runtime retiré. Puis les dossiers de build dont le projet n'existe plus ou qui n'en nomment aucun ;
# les caches partagés (ModuleCache.noindex…) n'ont pas de tiret et restent.
prune:
	xcrun simctl delete unavailable
	@xcrun simctl list devices available | grep '(Shutdown)' | grep -vF "    $${CHIMP_SIMULATOR:-iPhone 17 Pro} (" \
		| grep -oE '[0-9A-F-]{36}' | while read -r id; do echo "simctl delete $$id"; xcrun simctl delete "$$id"; done
	@for d in $(HOME)/Library/Developer/Xcode/DerivedData/*-*; do \
		p=$$(/usr/libexec/PlistBuddy -c 'Print :WorkspacePath' "$$d/info.plist" 2>/dev/null); \
		[ -n "$$p" ] && [ -e "$$p" ] || { echo "rm -rf $$d"; rm -rf "$$d"; }; \
	done

main:
	@test "$$(git branch --show-current)" = main || { echo "Not on main." >&2; exit 1; }
	@test -z "$$(git status --porcelain)" || { echo "The tree is not clean." >&2; exit 1; }

push: main
	git push rad main
	timeout 120 rad sync --announce
	git push origin main

# $(1) schéma, $(2) configuration, $(3) nom de l'archive.
define upload
	xcodebuild -project Chimp.xcodeproj -scheme "$(1)" -configuration $(2) -destination 'generic/platform=iOS' \
		-archivePath "$(ARCHIVES)/$(3)-$(REVISION).xcarchive" -allowProvisioningUpdates archive
	xcodebuild -exportArchive -archivePath "$(ARCHIVES)/$(3)-$(REVISION).xcarchive" \
		-exportOptionsPlist scripts/ExportOptions.plist -exportPath build/export-$(3) -allowProvisioningUpdates
endef

testflight: main test release-tests push
	$(call upload,Chimp Test,Beta,ChimpTest)

appstore: main test release-tests push
	$(call upload,Chimp Mainnet,Mainnet,ChimpMainnet)
