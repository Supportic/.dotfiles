#!/usr/bin/env bash
# Domain checker: inspect DNS, IP registration, TLS and (with --all) HTTP.
# Requires Bash 4+. For full functionality on Debian/Ubuntu:
#   apt install dnsutils openssl curl python3 coreutils

readonly DEFAULT_TIMEOUT=5
readonly MAX_TIMEOUT=300

usage() {
    cat <<'EOF'
Usage: check-domain-fixed.sh [OPTIONS] DOMAIN_OR_IP

Inspect DNS records, IP network registration and HTTPS certificate details.

Options:
  -a, --all       Include extra DNS records and HTTP/HTTPS redirects
  -t, --timeout N Timeout per network operation in seconds (1-300; default: 5)
  -h, --help      Show this help
  --              End option parsing

Examples:
  check-domain-fixed.sh example.com
  check-domain-fixed.sh --all example.com
  check-domain-fixed.sh 46.30.58.223
  check-domain-fixed.sh --timeout 10 https://example.com:8443/path
  check-domain-fixed.sh --all '[2001:db8::1]'

URL paths, queries and fragments are ignored; checks concern the host.
An explicit port applies to the URL's scheme (HTTPS for a bare host:port).
Use ASCII hostnames or Punycode for internationalized names.

Without dig, address and reverse lookups use the local system resolver;
other DNS record types are unavailable. Public IP registration uses rdap.org
and requires Python 3. Redirect checks use HTTP HEAD, not GET.
The report is best-effort: a completed report exits 0 even if a check fails;
invalid command-line arguments exit 1. It is not a monitoring health check.
EOF
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf '  ! %s\n' "$*" >&2
}

have() {
    command -v "$1" >/dev/null 2>&1
}

section() {
    if [[ -t 1 && -z ${NO_COLOR+x} && ${TERM:-dumb} != dumb ]]; then
        printf '\n\033[1;34m%s\033[0m\n' "$1"
    else
        printf '\n%s\n' "$1"
    fi
}

# Remote DNS, certificate and HTTP data can contain terminal control characters.
clean_text() {
    LC_ALL=C tr -d '\000-\010\013-\037\177'
}

print_property() {
    local value
    value=$(printf '%s' "$2" | clean_text)
    if [[ -n $1 ]]; then
        printf '  %-*s %s\n' "${PROPERTY_WIDTH:-16}" "($1)" "$value"
    else
        printf '  %s\n' "$value"
    fi
}

print_results() {
    local label=$1 values=$2 value
    while IFS= read -r value; do
        [[ -n "$value" ]] && print_property "$label" "$value"
    done <<< "$values"
    return 0
}

valid_timeout() {
    [[ $1 =~ ^[1-9][0-9]{0,2}$ ]] && (( 10#$1 <= MAX_TIMEOUT ))
}

has_timeout() {
    have timeout || have gtimeout
}

bounded() {
    if have timeout; then
        timeout -k 1s "${TIMEOUT}s" "$@"
    elif have gtimeout; then
        gtimeout -k 1s "${TIMEOUT}s" "$@"
    else
        return 125
    fi
}

# Strict IPv4/IPv6 validation, independent of Python or a DNS resolver.
is_ipv4() {
    local p
    local -a parts
    [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a parts <<< "$1"
    for p in "${parts[@]}"; do
        [[ $p == 0 || $p != 0* ]] && (( 10#$p <= 255 )) || return 1
    done
    return 0
}

is_ipv6() {
    local ip=$1 left right side field count=0 compressed=false
    local -a fields
    [[ $ip == *:* && $ip =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
    # An embedded IPv4 address occupies two hextets.
    if [[ $ip == *.* ]]; then
        is_ipv4 "${ip##*:}" || return 1
        ip="${ip%:*}:0:0"
    fi
    [[ $ip != *:::* ]] || return 1
    if [[ $ip == *::* ]]; then
        compressed=true
        left=${ip%%::*}
        right=${ip#*::}
        [[ $right != *::* ]] || return 1
    else
        left=$ip
        right=''
    fi
    for side in "$left" "$right"; do
        [[ -n $side ]] || continue
        [[ $side != :* && $side != *: ]] || return 1
        IFS=: read -r -a fields <<< "$side"
        for field in "${fields[@]}"; do
            [[ $field =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
            ((count += 1))
        done
    done
    if [[ $compressed == true ]]; then
        (( count < 8 ))
    else
        (( count == 8 ))
    fi
}

is_ip_address() {
    is_ipv4 "$1" || is_ipv6 "$1"
}

validate_host() {
    local host=$1 label
    local -a labels
    [[ -n $host ]] || die 'A hostname or IP address is required.'
    is_ip_address "$host" && return 0
    [[ $host != *:* && ! $host =~ ^[0-9.]+$ ]] ||
        die "Invalid IP address: $host"
    [[ ${#host} -le 253 && $host != .* && $host != *. && $host != *..* ]] ||
        die "Invalid hostname: $host"
    IFS=. read -r -a labels <<< "$host"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && $label =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] ||
            die "Invalid hostname: $host (use ASCII/Punycode)"
    done
}

# Sets TARGET, HTTP_PORT and HTTPS_PORT for the supplied host or URL.
parse_target() {
    local input=$1 scheme='' authority port='' host bracketed=false
    local bracket_re='^\[([^]]+)\](:([0-9]+))?$'
    local port_re='^([^:]+):([0-9]+)$'

    HTTP_PORT=80
    HTTPS_PORT=443
    if [[ $input =~ [[:space:][:cntrl:]] ]]; then
        die 'Whitespace/control characters are not allowed in the input.'
    fi
    if [[ $input == *://* ]]; then
        scheme=${input%%://*}
        scheme=${scheme,,}
        [[ $scheme == http || $scheme == https ]] ||
            die "Unsupported URL scheme: $scheme"
        input=${input#*://}
    fi
    authority=${input%%[/?#]*}
    [[ -n $authority && $authority != *@* ]] ||
        die 'A hostname is required; URLs with user credentials are not supported.'

    if [[ $authority =~ $bracket_re ]]; then
        host=${BASH_REMATCH[1]}
        port=${BASH_REMATCH[3]}
        bracketed=true
        is_ipv6 "$host" || die "Invalid bracketed IPv6 address: $host"
    elif is_ipv6 "$authority"; then
        [[ -z $scheme ]] || die 'An IPv6 address in a URL must use square brackets.'
        host=$authority
    elif [[ $authority =~ $port_re ]]; then
        host=${BASH_REMATCH[1]}
        port=${BASH_REMATCH[2]}
    else
        host=$authority
    fi
    if [[ -n $port ]]; then
        [[ ${#port} -le 5 ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) ||
            die "Invalid TCP port: $port"
        port=$((10#$port))
        if [[ $scheme == http ]]; then
            HTTP_PORT=$port
        else
            HTTPS_PORT=$port
        fi
    fi
    if [[ $bracketed == false ]]; then
        # A single final dot is valid for a fully qualified DNS name.
        host=${host%.}
    fi
    TARGET=${host,,}
    validate_host "$TARGET"
}

# DNS lookup status: 0 = success (possibly empty), 2 = failure,
# 3 = NXDOMAIN, 4 = unavailable/unsupported, 5 = no local resolver result.
query_dig() {
    local type=$1 output rc status
    shift
    local -a args=(-r "+time=$TIMEOUT" +tries=1 +nosearch +noall +comments +answer)
    if has_timeout; then
        output=$(bounded dig "${args[@]}" "$@" 2>&1)
        rc=$?
    else
        output=$(dig "${args[@]}" "$@" 2>&1)
        rc=$?
    fi
    if (( rc != 0 )); then
        warn "DNS query failed ($type, exit $rc)."
        return 2
    fi
    status=$(awk '/^;; ->>HEADER<<-/ {
        if (match($0, /status: [A-Z0-9]+/)) print substr($0,RSTART+8,RLENGTH-8)
    }' <<< "$output")
    case "$status" in
        NXDOMAIN) return 3 ;;
        NOERROR) ;;
        *) warn "DNS query returned ${status:-no DNS status} ($type)."; return 2 ;;
    esac
    # Filter by RR type, rather than dig +short (which prints CNAMEs
    # alongside address records). Keep quoted TXT strings intact.
    awk -v type="$type" '$0 !~ /^;/ && $3 == "IN" && $4 == type {
        sub(/^[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+/, "")
        print
    }' <<< "$output" | sort -u
}

local_lookup() {
    local type=$1 name=$2 result rc
    has_timeout || {
        warn 'Local resolver lookup skipped: timeout/gtimeout is not installed.'
        return 4
    }

    if have python3; then
        result=$(bounded python3 - "$type" "$name" <<'PY'
import socket
import sys
kind, name = sys.argv[1:]
try:
    if kind == "PTR":
        primary, aliases, _ = socket.gethostbyaddr(name)
        values = {primary}
        values.update(aliases)
    else:
        family = socket.AF_INET if kind == "A" else socket.AF_INET6
        values = {item[4][0] for item in socket.getaddrinfo(
            name, None, family, socket.SOCK_STREAM)}
    for value in sorted(values):
        print(value)
except socket.gaierror as err:
    if err.errno in (socket.EAI_NONAME, getattr(socket, "EAI_NODATA", None)):
        sys.exit(5)
    sys.exit(2)
except socket.herror as err:
    sys.exit(5 if err.errno in (1, 4) else 2)
except OSError:
    sys.exit(2)
PY
        )
        rc=$?
    elif have getent; then
        case "$type" in
            A) result=$(bounded getent ahostsv4 "$name"); rc=$? ;;
            AAAA) result=$(bounded getent ahostsv6 "$name"); rc=$? ;;
            PTR) result=$(bounded getent hosts "$name"); rc=$? ;;
        esac
        if (( rc == 0 )); then
            case "$type" in
                PTR) result=$(awk '{for (i=2; i<=NF; i++) print $i}' <<< "$result") ;;
                AAAA) result=$(awk 'tolower($1) !~ /^::ffff:/ {print $1}' <<< "$result") ;;
                *) result=$(awk '{print $1}' <<< "$result") ;;
            esac
        elif (( rc == 2 )); then
            rc=5
        fi
    else
        warn 'Neither dig, Python 3 nor getent is installed.'
        return 4
    fi

    case "$rc" in
        0) printf '%s\n' "$result" | sort -u ;;
        5) return 5 ;;
        *) warn "Local resolver lookup failed ($type, exit $rc)."; return 2 ;;
    esac
}

lookup_dns() {
    local type=$1 name=$2
    if have dig; then
        if [[ $type == PTR ]]; then
            query_dig PTR -x "$name"
        else
            query_dig "$type" -q "${name%.}." -t "$type"
        fi
    else
        case "$type" in
            A|AAAA|PTR) local_lookup "$type" "$name" ;;
            *) return 4 ;;
        esac
    fi
}

# Validate address results even when a resolver returns unexpected data.
lookup_addresses() {
    local type=$1 name=$2 values rc ip
    values=$(lookup_dns "$type" "$name")
    rc=$?
    (( rc == 0 )) || return "$rc"
    while IFS= read -r ip; do
        [[ -n $ip ]] || continue
        if [[ $type == A ]] && is_ipv4 "$ip"; then
            printf '%s\n' "$ip"
        elif [[ $type == AAAA ]] && is_ipv6 "$ip"; then
            printf '%s\n' "$ip"
        fi
    done <<< "$values" | sort -u
}

show_dns_result() {
    local label=$1 values=$2 status=$3
    case "$status" in
        0)
            if [[ -n $values ]]; then
                print_results "$label" "$values"
            elif have dig; then
                print_property "$label" 'No records found'
            else
                print_property "$label" 'No addresses returned by the local resolver'
            fi
            ;;
        2) print_property "$label" 'Lookup failed (not a confirmed absence of records)' ;;
        3) print_property "$label" 'Name does not exist (NXDOMAIN)' ;;
        4) print_property "$label" 'Unavailable (requires dig or a supported resolver)' ;;
        5) print_property "$label" 'No result from the local resolver' ;;
        *) print_property "$label" "Lookup failed (exit $status)" ;;
    esac
}

record_section() {
    local title=$1 type=$2 name=$3 values rc
    # An explicitly empty label avoids repeating the record type in its section.
    local label=${4-$type}
    section "$title"
    values=$(lookup_dns "$type" "$name")
    rc=$?
    show_dns_result "$label" "$values" "$rc"
}

check_records() {
    local host=$1 values rc
    section 'Target'
    print_property '' "$host"

    RESOLVED_IPV4=''
    RESOLVED_IPV6=''
    IPV4_STATUS=0
    IPV6_STATUS=0
    if is_ipv4 "$host"; then
        RESOLVED_IPV4=$host
        return 0
    elif is_ipv6 "$host"; then
        RESOLVED_IPV6=$host
        return 0
    fi

    if ! have dig; then
        warn 'dig is not installed; A/AAAA/PTR use the local resolver (may include /etc/hosts).'
    fi

    record_section 'Canonical Name (CNAME) - Domain Alias' CNAME "$host" ''

    section 'A Record (IPv4)'
    RESOLVED_IPV4=$(lookup_addresses A "$host")
    IPV4_STATUS=$?
    show_dns_result '' "$RESOLVED_IPV4" "$IPV4_STATUS"

    if [[ -n $WWW_HOST ]]; then
        section "A Record ($WWW_HOST)"
        values=$(lookup_addresses A "$WWW_HOST")
        rc=$?
        show_dns_result '' "$values" "$rc"
    fi

    section 'AAAA Record (IPv6)'
    RESOLVED_IPV6=$(lookup_addresses AAAA "$host")
    IPV6_STATUS=$?
    show_dns_result '' "$RESOLVED_IPV6" "$IPV6_STATUS"
}

# Do not transmit private, local, multicast or otherwise non-global IPs
# to an external RDAP service.
is_public_ip() {
    python3 - "$1" <<'PY'
import ipaddress
import sys
ip = ipaddress.ip_address(sys.argv[1])
ip = getattr(ip, "ipv4_mapped", None) or ip
sys.exit(0 if ip.is_global and not (
    ip.is_multicast or ip.is_reserved or ip.is_loopback or
    ip.is_link_local or ip.is_unspecified or getattr(ip, "is_site_local", False)
) else 1)
PY
}

print_rdap_details() {
    python3 -c '
import ipaddress
import json
import sys

try:
    data = json.load(sys.stdin)
    if not isinstance(data, dict) or data.get("errorCode"):
        sys.exit(1)
    # Do not present registration data for an unrelated network.
    address = ipaddress.ip_address(sys.argv[1])
    width = int(sys.argv[2])
    start = ipaddress.ip_address(data.get("startAddress"))
    end = ipaddress.ip_address(data.get("endAddress"))
    if start.version != address.version or end.version != address.version or not start <= address <= end:
        sys.exit(1)
    def val(value):
        return value if isinstance(value, str) else ""
    fields = [
        ("network", val(data.get("name"))),
        ("range", " - ".join(filter(None, [val(data.get("startAddress")), val(data.get("endAddress"))]))),
        ("type", val(data.get("type"))),
        ("country", val(data.get("country"))),
        ("handle", val(data.get("handle"))),
    ]
    def vcard_text(value):
        if isinstance(value, list):
            return " ".join(filter(None, (vcard_text(part) for part in value)))
        return " ".join(value.split()) if isinstance(value, str) else ""

    def add_names(mapping, names, roles):
        for name in names:
            if name:
                mapping.setdefault(name, set()).update(roles)

    def format_names(mapping):
        for name, roles in sorted(mapping.items()):
            yield "{} [{}]".format(name, ", ".join(sorted(roles))) if roles else name

    organizations = {}
    contacts = {}
    abuse_emails = set()
    entities = data.get("entities")
    pending = list(entities) if isinstance(entities, list) else []
    # RDAP may put abuse/technical/administrative contacts inside other entities.
    # Inspect all returned entities; do not make extra network requests.
    while pending:
        entity = pending.pop()
        if not isinstance(entity, dict):
            continue
        children = entity.get("entities")
        if isinstance(children, list):
            pending.extend(children)
        roles = entity.get("roles")
        roles = {role.lower() for role in roles if isinstance(role, str)} if isinstance(roles, list) else set()
        vcard = entity.get("vcardArray")
        if not isinstance(vcard, list) or len(vcard) < 2 or not isinstance(vcard[1], list):
            continue
        org_names, full_names, emails = set(), set(), set()
        kind = ""
        for item in vcard[1]:
            if not isinstance(item, list) or len(item) < 4 or not isinstance(item[0], str):
                continue
            prop = item[0].lower()
            value = vcard_text(item[3])
            if not value:
                continue
            if prop == "org":
                org_names.add(value)
            elif prop == "fn":
                full_names.add(value)
            elif prop == "kind":
                kind = value.lower()
            elif prop == "email":
                emails.add(value)
        if kind == "org":
            org_names.update(full_names)
        add_names(organizations, org_names, roles)
        add_names(contacts, full_names - org_names, roles)
        if "abuse" in roles:
            abuse_emails.update(emails)
    # Merge names which are also explicitly identified as organizations.
    for name in set(contacts) & set(organizations):
        organizations[name].update(contacts.pop(name))
    fields.extend(("organization", name) for name in format_names(organizations))
    fields.extend(("contact", name) for name in format_names(contacts))
    fields.extend(("abuse email", email) for email in sorted(abuse_emails))
    populated = False
    for label, value in fields:
        if value:
            print("  {:<{}} {}".format("({})".format(label), width, " ".join(value.splitlines())))
            populated = True
    sys.exit(0 if populated else 1)
except (ValueError, TypeError, AttributeError):
    sys.exit(1)
' "$2" "${PROPERTY_WIDTH:-18}" <<< "$1" | clean_text
}

check_ip_ownership() {
    local addresses address ptr response rc
    # Keep IP, RDAP organization and contact labels in a single column.
    local PROPERTY_WIDTH=18
    section 'IP Hosting / Network (registration, not physical hosting location)'
    addresses=$(printf '%s\n%s\n' "$RESOLVED_IPV4" "$RESOLVED_IPV6" |
        awk 'NF' | sort -u)
    if [[ -z $addresses ]]; then
        if (( IPV4_STATUS == 2 || IPV6_STATUS == 2 || IPV4_STATUS == 4 || IPV6_STATUS == 4 )); then
            printf '  No addresses available (one or more lookups failed or were unavailable)\n'
        else
            printf '  No IP addresses were resolved\n'
        fi
        return 0
    fi

    while IFS= read -r address; do
        [[ -n $address ]] || continue
        printf '\n'
        print_property IP "$address"
        ptr=$(lookup_dns PTR "$address")
        rc=$?
        show_dns_result PTR "$ptr" "$rc"

        if ! have curl || ! have python3; then
            print_property RDAP 'Unavailable (curl and Python 3 are required)'
            continue
        fi
        if ! is_public_ip "$address"; then
            print_property RDAP 'Skipped (not a public unicast IP)'
            continue
        fi
        # Disable user curl configuration and restrict redirects to HTTPS.
        response=$(curl --disable --silent --show-error --fail --location \
            --proto '=https' --proto-redir '=https' --max-redirs 5 \
            --max-time "$TIMEOUT" --max-filesize 2097152 \
            "https://rdap.org/ip/${address}")
        rc=$?
        if (( rc != 0 )); then
            warn "RDAP lookup failed for $address (curl exit $rc)."
        elif ! print_rdap_details "$response" "$address"; then
            warn "RDAP returned an invalid or incomplete response for $address."
        fi
    done <<< "$addresses"
}

certificate_epoch() {
    local raw=$1
    if have date && date -u -d "$raw" '+%s' 2>/dev/null; then
        return 0
    fi
    if have date && date -u -j -f '%b %e %T %Y %Z' "$raw" '+%s' 2>/dev/null; then
        return 0
    fi
    return 1
}

format_certificate_date() {
    local raw=$1 formatted
    if formatted=$(date -u -d "$raw" '+%d.%m.%Y, %H:%M:%S UTC' 2>/dev/null) ||
        formatted=$(date -u -j -f '%b %e %T %Y %Z' "$raw" '+%d.%m.%Y, %H:%M:%S UTC' 2>/dev/null); then
        printf '%s' "$formatted"
    else
        printf '%s' "$raw"
    fi
}

describe_certificate_expiry() {
    local raw=$1 epoch now diff days hours minutes
    epoch=$(certificate_epoch "$raw") || { printf 'expiry time unknown'; return; }
    now=$(date -u '+%s' 2>/dev/null) || { printf 'expiry time unknown'; return; }
    [[ $epoch =~ ^-?[0-9]+$ && $now =~ ^-?[0-9]+$ ]] ||
        { printf 'expiry time unknown'; return; }
    diff=$((epoch - now))
    if (( diff < 0 )); then
        diff=$((-diff))
        printf 'expired '
        if (( diff < 60 )); then
            printf 'less than a minute ago'
            return
        fi
    elif (( diff < 60 )); then
        printf 'expires in less than a minute'
        return
    else
        printf 'in '
    fi
    days=$((diff / 86400))
    hours=$((diff % 86400 / 3600))
    minutes=$((diff % 3600 / 60))
    if (( days > 0 )); then
        printf '%d day(s), %d hour(s)' "$days" "$hours"
    elif (( hours > 0 )); then
        printf '%d hour(s), %d minute(s)' "$hours" "$minutes"
    else
        printf '%d minute(s)' "$minutes"
    fi
    (( epoch >= now )) || printf ' ago'
}

url_host() {
    if is_ipv6 "$1"; then
        printf '[%s]' "$1"
    else
        printf '%s' "$1"
    fi
}

check_certificate() {
    local host=$1 endpoint output rc cert verification identity identity_rc
    local identity_matches=false
    local subject issuer serial san dates before after protocol cipher
    local -a args

    section 'TLS Certificate (HTTPS)'
    if ! have openssl || ! has_timeout; then
        warn 'TLS check requires openssl and timeout (or gtimeout).'
        return 0
    fi
    endpoint="$(url_host "$host"):$HTTPS_PORT"
    args=(-connect "$endpoint" -showcerts)
    if ! is_ip_address "$host"; then
        args+=(-servername "$host")
    fi

    # Keep verification enabled, but do not abort on a verification error:
    # expired, self-signed and incomplete-chain certificates are useful
    # diagnostic results. All metadata comes from this same handshake.
    output=$(bounded openssl s_client "${args[@]}" </dev/null 2>&1)
    rc=$?
    cert=$(awk '/^-----BEGIN CERTIFICATE-----$/ && !done {p=1}
        p {print}
        /^-----END CERTIFICATE-----$/ && p {p=0; done=1}' <<< "$output")
    if [[ -z $cert ]] || ! openssl x509 -noout <<< "$cert" >/dev/null 2>&1; then
        # No certificate is available to inspect. Keep the report concise.
        warn "Unable to establish a verified TLS connection to $endpoint."
        return 0
    fi
    print_property endpoint "$endpoint"
    if (( rc != 0 )); then
        warn "TLS command did not complete successfully (exit $rc); displaying the received certificate."
    fi

    verification=$(awk '/Verify return code:/ {
        sub(/^.*Verify return code:[[:space:]]*/, ""); value=$0
    } END {print value}' <<< "$output")
    if [[ $verification == '0 (ok)' && $rc == 0 ]]; then
        print_property trust 'Verified by local OpenSSL trust store (revocation not checked)'
    elif [[ -n $verification && $verification != '0 (ok)' ]]; then
        print_property trust "Verification failed: $verification"
    else
        print_property trust 'Verification not confirmed'
    fi

    if is_ip_address "$host"; then
        identity=$(openssl x509 -noout -checkip "$host" <<< "$cert" 2>&1)
        identity_rc=$?
    else
        identity=$(openssl x509 -noout -checkhost "$host" <<< "$cert" 2>&1)
        identity_rc=$?
    fi
    # Some older OpenSSL versions return zero even for an identity mismatch.
    case "$identity" in
        *' does NOT match certificate'*) print_property identity "$host (does not match)" ;;
        *' does match certificate'*)
            identity_matches=true
            print_property identity "$host (matches)"
            ;;
        *) print_property identity "Not confirmed (OpenSSL exit $identity_rc)" ;;
    esac
    if [[ $verification != '0 (ok)' || $rc != 0 || $identity_matches != true ]]; then
        warn "Unable to establish a verified TLS connection to $endpoint."
    fi

    subject=$(openssl x509 -noout -subject <<< "$cert" 2>/dev/null)
    issuer=$(openssl x509 -noout -issuer <<< "$cert" 2>/dev/null)
    serial=$(openssl x509 -noout -serial <<< "$cert" 2>/dev/null)
    san=$(openssl x509 -noout -ext subjectAltName <<< "$cert" 2>/dev/null |
        sed '1d; s/^[[:space:]]*//' | paste -sd ' ' -)
    dates=$(openssl x509 -noout -dates <<< "$cert" 2>/dev/null)
    before=$(sed -n 's/^notBefore=//p' <<< "$dates")
    after=$(sed -n 's/^notAfter=//p' <<< "$dates")

    protocol=$(awk '
        /^[[:space:]]*Protocol[[:space:]]*:/ {sub(/^[^:]*:[[:space:]]*/, ""); p=$0}
        /^(New|Reused), / {split($0,a,", "); if (p=="") p=a[2]}
        END {print p}' <<< "$output")
    cipher=$(awk '
        /^[[:space:]]*Cipher[[:space:]]*:/ {sub(/^[^:]*:[[:space:]]*/, ""); c=$0}
        /^(New|Reused), .*Cipher is / {if (c=="") {sub(/^.*Cipher is /,""); c=$0}}
        END {print c}' <<< "$output")

    [[ -n $subject ]] && print_property subject "${subject#subject=}"
    [[ -n $issuer ]] && print_property issuer "${issuer#issuer=}"
    [[ -n $serial ]] && print_property serial "${serial#serial=}"
    [[ -n $san ]] && print_property SAN "$san"
    [[ -n $protocol ]] && print_property protocol "$protocol"
    [[ -n $cipher && $cipher != '(NONE)' ]] && print_property cipher "$cipher"
    [[ -n $before ]] && print_property 'valid from' "$(format_certificate_date "$before")"
    [[ -n $after ]] && print_property expires "$(format_certificate_date "$after") ($(describe_certificate_expiry "$after"))"
    return 0
}

check_all_records() {
    local host=$1
    record_section 'Nameservers (NS)' NS "$host"
    record_section 'Mail Servers (MX)' MX "$host"
    record_section 'TXT Records (including SPF)' TXT "$host"
    record_section 'DMARC (TXT at _dmarc)' TXT "_dmarc.$host"
    record_section 'CAA Records' CAA "$host"
    record_section 'SOA Record' SOA "$host"
    record_section 'DNSSEC (DNSKEY presence only; not validation)' DNSKEY "$host"
    record_section 'MTA-STS (TXT)' TXT "_mta-sts.$host"
    record_section 'TLS Reporting (TXT)' TXT "_smtp._tls.$host"
}

make_url() {
    local scheme=$1 host=$2 port=$3 result
    result="$scheme://$(url_host "$host")"
    if [[ $scheme == http && $port != 80 || $scheme == https && $port != 443 ]]; then
        result+=":$port"
    fi
    printf '%s/' "$result"
}

# Show the redirect chain and selected headers of the final response only.
# HEAD results may differ from GET; 4xx/5xx are meaningful HTTP responses.
print_http_response() {
    awk -v width="${PROPERTY_WIDTH:-28}" '
        function property(label, value) {
            return sprintf("  %-*s %s", width, "(" label ")", value)
        }
        {sub(/\r$/, "")}
        /^HTTP\/[0-9.]+ [0-9][0-9][0-9]/ {
            for (i in headers) delete headers[i]
            n=0
            print property("response", $0)
            next
        }
        /^__CHECK_DOMAIN_FINAL_URL__/ {
            sub(/^__CHECK_DOMAIN_FINAL_URL__/, "")
            url=$0
            next
        }
        /^__CHECK_DOMAIN_HTTP_CODE__/ {
            sub(/^__CHECK_DOMAIN_HTTP_CODE__/, "")
            code=$0
            next
        }
        /^[^:[:space:]]+:/ {
            colon=index($0, ":")
            name=tolower(substr($0,1,colon-1))
            value=substr($0,colon+1)
            sub(/^[[:space:]]+/, "", value)
            if (name=="location") print property("location", value)
            if (name=="server" || name=="strict-transport-security" ||
                name=="content-security-policy" || name=="x-frame-options" ||
                name=="x-content-type-options" || name=="referrer-policy") {
                headers[++n]=property(name, value)
            }
        }
        END {
            if (url!="") print property("final URL", url)
            if (code!="" && code!="000") print property("HTTP status", code)
            for (i=1;i<=n;i++) print headers[i]
        }' <<< "$1" | clean_text
}

check_redirects() {
    local host=$1 candidate target scheme port result rc
    # Accommodate the longest security header, including parentheses.
    local PROPERTY_WIDTH=28
    local -a hosts=("$host")
    section 'Redirects and HTTP Headers (HEAD)'
    if ! have curl; then
        warn 'curl is not installed; redirect checks are unavailable.'
        return 0
    fi
    [[ -z $WWW_HOST ]] || hosts+=("$WWW_HOST")
    for candidate in "${hosts[@]}"; do
        for scheme in http https; do
            if [[ $scheme == http ]]; then port=$HTTP_PORT; else port=$HTTPS_PORT; fi
            target=$(make_url "$scheme" "$candidate" "$port")
            printf '\n'
            print_property start "$target"
            result=$(curl --disable --location --max-redirs 10 \
                --max-time "$TIMEOUT" --silent --show-error \
                --proto '=http,https' --proto-redir '=http,https' \
                --head --dump-header - --output /dev/null \
                --write-out '\n__CHECK_DOMAIN_FINAL_URL__%{url_effective}\n__CHECK_DOMAIN_HTTP_CODE__%{http_code}\n' \
                "$target")
            rc=$?
            if [[ -n $result ]]; then
                print_http_response "$result"
            fi
            if (( rc != 0 )); then
                warn "HTTP check incomplete for $target (curl exit $rc)."
            fi
        done
    done
}

# Also usable by sourcing the file and running: domain example.com --all
domain() (
    # Keep shell options and invalid-input exits isolated when sourced.
    set -o pipefail
    local LC_ALL=C
    export LC_ALL
    local target=${1:-} show_all=${2:-}
    local TIMEOUT=${TIMEOUT:-$DEFAULT_TIMEOUT}
    local TARGET HTTP_PORT HTTPS_PORT WWW_HOST=''
    local RESOLVED_IPV4 RESOLVED_IPV6 IPV4_STATUS IPV6_STATUS
    valid_timeout "$TIMEOUT" || die "Timeout must be an integer from 1 to $MAX_TIMEOUT."
    parse_target "$target"
    if ! is_ip_address "$TARGET" && [[ $TARGET == *.* && $TARGET != www.* ]] &&
        (( ${#TARGET} <= 249 )); then
        WWW_HOST="www.$TARGET"
    fi

    check_records "$TARGET"
    check_ip_ownership
    check_certificate "$TARGET"
    if [[ $show_all == --all || $show_all == -a ]]; then
        if is_ip_address "$TARGET"; then
            section 'Additional DNS Records'
            printf '  Skipped for an IP address (no domain was supplied).\n'
        else
            check_all_records "$TARGET"
        fi
        check_redirects "$TARGET"
    fi
    return 0
)

main() {
    local TIMEOUT=$DEFAULT_TIMEOUT show_all='' target='' end_options=false
    while (($#)); do
        if [[ $end_options == false ]]; then
            case "$1" in
                -a|--all) show_all=--all; shift; continue ;;
                -t|--timeout)
                    (($# >= 2)) || die "Option $1 requires a value."
                    TIMEOUT=$2
                    valid_timeout "$TIMEOUT" || die "Timeout must be an integer from 1 to $MAX_TIMEOUT."
                    shift 2; continue ;;
                -h|--help) usage; return 0 ;;
                --) end_options=true; shift; continue ;;
                -*) die "Unknown option: $1" ;;
            esac
        fi
        [[ -z $target && -n $1 ]] || die 'Specify exactly one nonempty hostname or IP address.'
        target=$1
        shift
    done
    [[ -n $target ]] || { usage >&2; die 'A hostname or IP address is required.'; }
    domain "$target" "$show_all"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
