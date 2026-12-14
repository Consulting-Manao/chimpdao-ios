#!/bin/sh
# Le test de chaque changement : le schéma Chimp (Debug), sur un seul simulateur, avec un dossier de build gardé d'une
# session à l'autre (le build suivant est incrémental). Moins de 5 minutes ; une minute et demie de tests.
#
#   scripts/test.sh                                        tout
#   scripts/test.sh -only-testing:ChimpTests/SettingsTests une suite (ou ChimpTests/Suite/test())
#   CHIMP_CONFIGURATION=ReleaseTests scripts/test.sh       le build optimisé, avant une archive seulement
#
# CHIMP_SIMULATOR choisit un autre simulateur (nom ou UDID). Les tests tournent sur ce simulateur même : sans
# `-parallel-testing-enabled NO`, xcodebuild en démarre un clone à chaque lancement (Swift Testing reste parallèle dans
# l'app). /usr/bin d'abord : le rsync de Homebrew casse Xcode.
set -eu
cd "$(dirname "$0")/.."
export PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH

configuration=${CHIMP_CONFIGURATION:-Debug}
scheme=Chimp
[ "$configuration" = ReleaseTests ] && scheme="Chimp Release Tests"
simulator=${CHIMP_SIMULATOR:-iPhone 17 Pro}
case $simulator in
  *-*-*-*-*) destination="id=$simulator" ;;
  *) destination="platform=iOS Simulator,name=$simulator" ;;
esac

exec xcodebuild test -quiet \
  -project Chimp.xcodeproj -scheme "$scheme" -configuration "$configuration" \
  -destination "$destination" \
  -derivedDataPath "$HOME/Library/Developer/Xcode/DerivedData/chimp-tests-$configuration" \
  -skipPackageUpdates -disableAutomaticPackageResolution \
  -parallel-testing-enabled NO \
  "$@"
