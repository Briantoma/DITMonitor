#!/bin/zsh
# Runs the relay locally and checks it: zsh relay/test.sh
cd ${0:A:h}
export PATH=$HOME/.local/node/bin:$PATH
npx --yes wrangler dev --port 8799 >"${TMPDIR:-/tmp}/dit-relay-dev.log" 2>&1 &
DEV=$!
trap "kill $DEV 2>/dev/null" EXIT
for i in {1..60}; do curl -s localhost:8799/ >/dev/null && break; sleep 0.5; done
R=http://localhost:8799; ID=AbCdEfGhIjKlMnOpQrStUvWx; fails=0
check() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2', expected '$3'"; fails=$((fails+1)); fi }
check "home"              "$(curl -s $R/)"                                               "DIT Monitor relay"
check "empty box"         "$(curl -s -o /dev/null -w '%{http_code}' $R/pair/$ID)"        "404"
check "bad id"            "$(curl -s -o /dev/null -w '%{http_code}' $R/pair/short)"      "404"
check "leave a box"       "$(curl -s -o /dev/null -w '%{http_code}' -X PUT --data 'sealed' $R/pair/$ID)" "204"
check "collect it"        "$(curl -s $R/pair/$ID)"                                       "sealed"
check "only once"         "$(curl -s -o /dev/null -w '%{http_code}' $R/pair/$ID)"        "404"
check "too large"         "$(head -c 5000 /dev/zero | tr '\0' a | curl -s -o /dev/null -w '%{http_code}' -X PUT --data-binary @- $R/pair/$ID)" "413"
check "page may send"     "$(curl -s -D - -o /dev/null -X OPTIONS -H 'Origin: https://briantoma.github.io' $R/pair/$ID | grep -i '^access-control-allow-origin' | tr -d '\r' | cut -d' ' -f2)" "https://briantoma.github.io"
check "other sites can't" "$(curl -s -D - -o /dev/null -X OPTIONS -H 'Origin: https://example.com' $R/pair/$ID | grep -ic '^access-control-allow-origin')" "0"
L=$R/live/$ID
check "no status yet"     "$(curl -s -o /dev/null -w '%{http_code}' $L)"                 "404"
check "needs a write key" "$(curl -s -o /dev/null -w '%{http_code}' -X PUT --data 'x' $L)" "401"
check "first write"       "$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H 'x-write-key: aaaaaaaaaaaaaaaaaaaaaaaa' --data 'status1' $L)" "204"
check "read it"           "$(curl -s $L)"                                                "status1"
check "says when"         "$(curl -s -D - -o /dev/null $L | grep -ic '^x-updated')"      "1"
check "other writer"      "$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H 'x-write-key: bbbbbbbbbbbbbbbbbbbbbbbb' --data 'evil' $L)" "403"
check "too often"         "$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H 'x-write-key: aaaaaaaaaaaaaaaaaaaaaaaa' --data 'status2' $L)" "429"
check "page may read"     "$(curl -s -D - -o /dev/null -X OPTIONS -H 'Origin: https://briantoma.github.io' $L | grep -i '^access-control-allow-methods' | tr -d '\r' | cut -d' ' -f2)" "GET"
check "live size cap"     "$(head -c 17000 /dev/zero | tr '\0' a | curl -s -o /dev/null -w '%{http_code}' -X PUT -H 'x-write-key: aaaaaaaaaaaaaaaaaaaaaaaa' --data-binary @- $L)" "413"
exit $fails
