#!/usr/bin/env bash
# Cloudflare setup for escolent.com, run from GitHub Actions.
set -uo pipefail
DOMAIN="escolent.com"
API="https://api.cloudflare.com/client/v4"

public_dns() {
  echo "## Public DNS right now"
  for t in NS SOA A AAAA MX TXT CAA; do
    echo "--- $DOMAIN $t"; dig +short "$DOMAIN" "$t" @1.1.1.1
  done
  for h in www demo mail _dmarc autodiscover google._domainkey default._domainkey; do
    echo "--- $h.$DOMAIN"; dig +short "$h.$DOMAIN" ANY @1.1.1.1; dig +short "$h.$DOMAIN" CNAME @1.1.1.1; dig +short "$h.$DOMAIN" A @1.1.1.1; dig +short "$h.$DOMAIN" TXT @1.1.1.1
  done
  echo "--- registrar (whois)"; whois "$DOMAIN" 2>/dev/null | grep -iE "registrar:|name server|status" | head -12 || true
}

if [ -z "${CLOUDFLARE_API_TOKEN:-}" ]; then
  public_dns
  echo "::warning::CLOUDFLARE_API_TOKEN secret is not set, so only public DNS was checked."
  exit 0
fi

cf() { curl -sS -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H "Content-Type: application/json" "$@"; }
ACCOUNT_ID=$(cf "$API/accounts" | jq -r '.result[0].id')
echo "Account found: $([ -n "$ACCOUNT_ID" ] && [ "$ACCOUNT_ID" != null ] && echo yes || echo no)"
zone_id() { cf "$API/zones?name=$DOMAIN" | jq -r '.result[0].id // empty'; }
show_zone() {
  local z; z=$(zone_id)
  if [ -z "$z" ]; then echo "Zone $DOMAIN: not on Cloudflare yet"; return; fi
  cf "$API/zones/$z" | jq '{status: .result.status, name_servers: .result.name_servers, original_name_servers: .result.original_name_servers}'
  echo "## DNS records in Cloudflare"
  cf "$API/zones/$z/dns_records?per_page=100" | jq -r '.result[] | [.id, .type, .name, .content, (.proxied|tostring)] | @tsv'
}
show_workers() {
  echo "## Worker custom domains"
  cf "$API/accounts/$ACCOUNT_ID/workers/domains" | jq -r '.result[]? | [.hostname, .service] | @tsv'
  echo "## Workers"
  cf "$API/accounts/$ACCOUNT_ID/workers/scripts" | jq -r '.result[]?.id'
  echo "## workers.dev subdomain"
  cf "$API/accounts/$ACCOUNT_ID/workers/subdomain" | jq -r '.result.subdomain // empty'
}

case "$ACTION" in
  status)
    public_dns; show_zone; show_workers ;;
  add-zone)
    if [ -n "$(zone_id)" ]; then echo "Zone already exists."; else
      cf -X POST "$API/zones" --data "{\"name\":\"$DOMAIN\",\"account\":{\"id\":\"$ACCOUNT_ID\"},\"type\":\"full\"}" | jq '{success, errors}'
    fi
    z=$(zone_id)
    # Quick scan imports the records the domain has today, so mail keeps working.
    cf -X POST "$API/zones/$z/dns_records/scan/trigger" | jq '{success, errors}' || true
    sleep 20
    cf "$API/zones/$z/dns_records/scan/review" | jq -r '.result[]? | [.type, .name, .content] | @tsv' || true
    cf -X POST "$API/zones/$z/dns_records/scan" | jq '{success, result}' || true
    show_zone ;;
  attach-domains)
    z=$(zone_id)
    for pair in "escolent.com:escolent-landing" "www.escolent.com:escolent-landing" "demo.escolent.com:escolent-student-demo"; do
      host=${pair%%:*}; svc=${pair##*:}
      echo "--- $host -> $svc"
      cf -X PUT "$API/accounts/$ACCOUNT_ID/workers/domains" --data "{\"hostname\":\"$host\",\"service\":\"$svc\",\"zone_id\":\"$z\",\"environment\":\"production\"}" | jq '{success, errors}'
    done
    show_workers ;;
  workers-subdomain)
    # A workers.dev subdomain is free and needed before the first Worker deploy.
    cur=$(cf "$API/accounts/$ACCOUNT_ID/workers/subdomain" | jq -r '.result.subdomain // empty')
    if [ -n "$cur" ]; then echo "Already registered: $cur.workers.dev"; else
      for name in ${SUBDOMAIN:-escolent escolent-app escolent-site}; do
        echo "--- trying $name"
        out=$(cf -X PUT "$API/accounts/$ACCOUNT_ID/workers/subdomain" --data "{\"subdomain\":\"$name\"}")
        echo "$out" | jq '{success, errors}'
        [ "$(echo "$out" | jq -r .success)" = true ] && break
      done
    fi
    show_workers ;;
  private-email)
    # Move mail from Google Workspace to Namecheap Private Email.
    # Values from Namecheap's "records for domains with third-party DNS" help page.
    z=$(zone_id)
    recs() { cf "$API/zones/$z/dns_records?per_page=100"; }
    echo "## Removing Google mail records"
    for id in $(recs | jq -r '.result[] | select((.type=="MX" and (.content|ascii_downcase|test("google"))) or (.type=="TXT" and .name=="google._domainkey.escolent.com")) | .id'); do
      cf "$API/zones/$z/dns_records/$id" | jq -r '.result | [.type, .name, .content[0:60]] | @tsv'
      cf -X DELETE "$API/zones/$z/dns_records/$id" | jq -c '{success, errors}'
    done
    add() { # type name content [priority]
      if recs | jq -e --arg t "$1" --arg n "$2" --arg c "$3" '.result[] | select(.type==$t and .name==$n and (.content|gsub("\"";""))==$c)' >/dev/null; then
        echo "exists: $1 $2 $3"; return; fi
      local body
      body=$(jq -nc --arg t "$1" --arg n "$2" --arg c "$3" --arg p "${4:-}" '{type:$t,name:$n,content:$c,ttl:1,proxied:false} + (if $p=="" then {} else {priority:($p|tonumber)} end)')
      echo "add: $1 $2 $3"; cf -X POST "$API/zones/$z/dns_records" --data "$body" | jq -c '{success, errors}'
    }
    echo "## Adding Namecheap Private Email records"
    add MX escolent.com mx1.privateemail.com 10
    add MX escolent.com mx2.privateemail.com 10
    add TXT escolent.com "v=spf1 include:spf.privateemail.com ~all"
    add CNAME autodiscover.escolent.com privateemail.com
    add CNAME autoconfig.escolent.com privateemail.com
    sleep 20
    show_zone
    echo "## Public answers"
    for r in 1.1.1.1 8.8.8.8; do
      echo "$r MX: $(dig +short escolent.com MX @$r | tr '\n' ' ')"
      echo "$r TXT: $(dig +short escolent.com TXT @$r | tr '\n' ' ')"
    done ;;
  add-txt)
    # Add one TXT record (DNS only). Inputs: record_name, record_value.
    z=$(zone_id)
    [ -n "${RECORD_NAME:-}" ] && [ -n "${RECORD_VALUE:-}" ] || { echo "record_name and record_value are required"; exit 1; }
    body=$(jq -nc --arg n "$RECORD_NAME" --arg c "$RECORD_VALUE" '{type:"TXT",name:$n,content:$c,ttl:1,proxied:false}')
    cf -X POST "$API/zones/$z/dns_records" --data "$body" | jq -c '{success, errors}'
    sleep 15
    for r in 1.1.1.1 8.8.8.8; do echo "$r: $(dig +short "$RECORD_NAME" TXT @$r | tr -d '" \n')"; done ;;
  dns-check)
    # Compare answers from several public resolvers.
    for r in 1.1.1.1 8.8.8.8 9.9.9.9 208.67.222.222; do
      for h in escolent.com www.escolent.com demo.escolent.com; do
        echo "$r $h A=[$(dig +short "$h" A @$r | tr '\n' ' ')] AAAA=[$(dig +short "$h" AAAA @$r | tr '\n' ' ')]"
      done
    done
    for h in escolent.com www.escolent.com; do dig "$h" A @colette.ns.cloudflare.com +noall +answer +authority; done
    for h in escolent.com www.escolent.com demo.escolent.com; do
      echo "--- $h"; curl -sS -o /dev/null -w "%{http_code}\n" "https://$h/" || true
    done
    show_workers ;;
  activate)
    # Ask Cloudflare to re-check the nameservers now instead of waiting.
    z=$(zone_id)
    cf -X PUT "$API/zones/$z/activation_check" | jq '{success, errors}'
    sleep 30
    show_zone
    echo "## Live checks"
    for h in escolent.com www.escolent.com demo.escolent.com; do
      echo "--- $h"; dig +short "$h" A @1.1.1.1; curl -sS -o /dev/null -w "%{http_code} %{redirect_url}\n" "https://$h/" || true
    done ;;
  delete-record)
    z=$(zone_id)
    [ -n "$RECORD_ID" ] || { echo "record_id is required"; exit 1; }
    cf "$API/zones/$z/dns_records/$RECORD_ID" | jq -r '.result | [.type, .name, .content] | @tsv'
    cf -X DELETE "$API/zones/$z/dns_records/$RECORD_ID" | jq '{success, errors}' ;;
  *) echo "Unknown action: $ACTION"; exit 1 ;;
esac
