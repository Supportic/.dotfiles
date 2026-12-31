#!/usr/bin/env bash

# Domain-Check: inspect DNS and HTTPS information for a domain.

set -o pipefail

readonly DEFAULT_TIMEOUT=5

usage() {
    cat <<'EOF'
Usage: domainchecker.sh [OPTIONS] DOMAIN_OR_IP

Check A/AAAA records and TLS certificate details for a domain.
Also shows reverse DNS and IP network registration details for resolved addresses.

Options:
  -a, --all       Include NS, MX, TXT/DMARC, and redirect information
  -t, --timeout N Network timeout in seconds (default: 5)
  -h, --help      Show this help

Examples:
  domainchecker.sh example.com
  domainchecker.sh --all example.com
  domainchecker.sh 46.30.58.223
  domainchecker.sh --timeout 10 https://example.com

If a command is unavailable, the script uses a built-in fallback where possible.
IP registration lookups use the public RDAP service at rdap.org.
EOF
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf '  ! %s\n' "$*" >&2
}

section() {
    printf '\n\033[1;34m%s\033[0m\n' "$1"
}

print_results() {
    local label=$1
    local values=$2
    local value

    if [[ -n "$values" ]]; then
        while IFS= read -r value; do
            [[ -n "$value" ]] && printf '  (%s) %s\n' "$label" "$value"
        done <<< "$values"
    else
        printf '  (%s) No records found\n' "$label"
    fi
}

print_plain_results() {
    local values=$1
    local value

    if [[ -n "$values" ]]; then
        while IFS= read -r value; do
            [[ -n "$value" ]] && printf '  %s\n' "$value"
        done <<< "$values"
    else
        printf '  No records found\n'
    fi
}

print_certificate_property() {
    local property=$1
    local value=$2

    printf '  %-12s %s\n' "($property)" "$value"
}

is_ip_address() {
    local address=$1

    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import ipaddress, sys; ipaddress.ip_address(sys.argv[1])' "$address" \
            >/dev/null 2>&1
        return
    fi

    [[ "$address" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] &&
        awk -F. 'NF == 4 && $1 <= 255 && $2 <= 255 && $3 <= 255 && $4 <= 255 {
            for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/) exit 1
            exit 0
        }
        { exit 1 }' <<< "$address"
}

format_certificate_date() {
    local raw_date=$1

    if command -v date >/dev/null 2>&1; then
        date -u -d "$raw_date" '+%d.%m.%Y, %H:%M:%S' 2>/dev/null
    else
        printf '%s' "$raw_date"
    fi
}

describe_certificate_expiry() {
    local raw_date=$1
    local expiry_epoch
    local now_epoch
    local difference
    local days
    local hours
    local minutes

    if ! command -v date >/dev/null 2>&1; then
        printf 'date unavailable'
        return
    fi

    expiry_epoch=$(date -u -d "$raw_date" '+%s' 2>/dev/null)
    now_epoch=$(date -u '+%s')
    [[ "$expiry_epoch" =~ ^[0-9]+$ ]] || {
        printf 'unknown'
        return
    }

    difference=$((expiry_epoch - now_epoch))
    if ((difference >= 0)); then
        days=$((difference / 86400))
        hours=$((difference % 86400 / 3600))
        minutes=$((difference % 3600 / 60))
        if ((days > 0)); then
            printf 'in %d %s' "$days" "$([[ $days == 1 ]] && printf 'day' || printf 'days')"
        elif ((hours > 0)); then
            printf 'in %d %s' "$hours" "$([[ $hours == 1 ]] && printf 'hour' || printf 'hours')"
        else
            printf 'in %d %s' "$minutes" "$([[ $minutes == 1 ]] && printf 'minute' || printf 'minutes')"
        fi
    else
        difference=$((-difference))
        days=$((difference / 86400))
        hours=$((difference % 86400 / 3600))
        if ((days > 0)); then
            printf 'expired %d %s ago' "$days" "$([[ $days == 1 ]] && printf 'day' || printf 'days')"
        elif ((hours > 0)); then
            printf 'expired %d %s ago' "$hours" "$([[ $hours == 1 ]] && printf 'hour' || printf 'hours')"
        else
            printf 'expired less than an hour ago'
        fi
    fi
}

normalize_domain() {
    local domain=$1

    domain=${domain#*://}
    domain=${domain%%/*}
    if [[ "$domain" =~ ^\[([^]]+)\](:[0-9]+)?$ ]]; then
        domain=${BASH_REMATCH[1]}
    elif [[ "$domain" != *:*:* ]]; then
        domain=${domain%%:*}
    fi
    domain=${domain%.}
    printf '%s' "${domain,,}"
}

validate_domain() {
    local domain=$1
    local label

    [[ -n "$domain" ]] || die "A domain name is required."
    if is_ip_address "$domain"; then
        return 0
    fi
    [[ ${#domain} -le 253 ]] || die "Domain name is too long."
    [[ "$domain" != *'..'* ]] || die "Domain name contains an empty label."

    IFS='.' read -r -a labels <<< "$domain"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 ]] || die "A domain label exceeds 63 characters: $label"
        [[ "$label" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] ||
            die "Invalid domain name: $domain"
    done
}

run_dig() {
    if command -v dig >/dev/null 2>&1; then
        dig +time="$TIMEOUT" +tries=1 "$@"
    elif command -v getent >/dev/null 2>&1 && [[ "$1" == "-t" ]]; then
        local record=$2
        local name=$3
        case "$record" in
            A) getent ahostsv4 "$name" 2>/dev/null | awk '{print $1}' | sort -u ;;
            AAAA) getent ahostsv6 "$name" 2>/dev/null | awk '{print $1}' | sort -u ;;
            NS) getent hosts "$name" 2>/dev/null ;;
            CNAME) getent hosts "$name" 2>/dev/null ;;
            MX|TXT|CAA|SOA|DNSKEY|TLSA) warn "getent cannot query $record records; install 'dig' for full DNS support." ;;
        esac
    else
        warn "Neither 'dig' nor a usable 'getent' fallback is available."
    fi
}

lookup_ptr() {
    local address=$1

    if command -v dig >/dev/null 2>&1; then
        dig +time="$TIMEOUT" +tries=1 -x "$address" +short
    elif command -v getent >/dev/null 2>&1; then
        getent hosts "$address" 2>/dev/null | awk 'NR == 1 {print $2}'
    else
        warn "Neither 'dig' nor 'getent' is available for reverse DNS lookups."
    fi
}

print_rdap_details() {
    local response=$1

    if command -v python3 >/dev/null 2>&1; then
        printf '%s' "$response" | python3 -c '
import json
import sys

try:
    data = json.load(sys.stdin)
except (ValueError, TypeError):
    sys.exit(1)

fields = (
    ("network", data.get("name")),
    ("range", " - ".join(filter(None, (data.get("startAddress"), data.get("endAddress"))))),
    ("type", data.get("type")),
    ("country", data.get("country")),
)
for label, value in fields:
    if value:
        print(f"  ({label}) {value}")

organizations = set()
for entity in data.get("entities", []):
    vcard = entity.get("vcardArray", [])
    if len(vcard) > 1:
        for item in vcard[1]:
            if len(item) > 3 and item[0] in ("fn", "org") and item[3]:
                value = item[3]
                if isinstance(value, list):
                    value = " ".join(str(part) for part in value)
                organizations.add(str(value))
for organization in sorted(organizations):
    print(f"  (organization) {organization}")
'
    elif command -v jq >/dev/null 2>&1; then
        printf '%s' "$response" | jq -r '
            ["name", "type", "country", "startAddress", "endAddress"][] as $key
            | .[$key] // empty
            | "  (\($key)) \(.)"
        ' 2>/dev/null
    else
        warn "Install Python 3 or jq to parse RDAP network details."
        return 1
    fi
}

check_ip_ownership() {
    local domain=$1
    local addresses
    local address
    local ptr
    local response

    section "IP Hosting / Network"
    if is_ip_address "$domain"; then
        addresses=$domain
    else
        addresses=$( {
            run_dig -t A "$domain" +short
            run_dig -t AAAA "$domain" +short
        } | sort -u )
    fi

    if [[ -z "$addresses" ]]; then
        printf '  No IP addresses were resolved\n'
        return
    fi

    while IFS= read -r address; do
        [[ -n "$address" ]] || continue
        printf '\n  (IP) %s\n' "$address"

        ptr=$(lookup_ptr "$address")
        if [[ -n "$ptr" ]]; then
            print_certificate_property "PTR" "$ptr"
        else
            print_certificate_property "PTR" "No reverse DNS record"
        fi

        if ! command -v curl >/dev/null 2>&1; then
            warn "curl is not installed; RDAP registration details are unavailable."
            continue
        fi

        response=$(curl --location --fail --silent --show-error \
            --max-time "$TIMEOUT" "https://rdap.org/ip/${address}" 2>/dev/null) || {
            warn "RDAP lookup failed for $address."
            continue
        }
        if ! print_rdap_details "$response"; then
            warn "Could not parse RDAP response for $address."
        fi
    done <<< "$addresses"
}

check_records() {
    local domain=$1
    local values
    local cname

    section "Domain"
    printf '  (apex) %s\n' "$domain"

    if is_ip_address "$domain"; then
        section "IP Address"
        print_plain_results "$domain"
        return
    fi

    section "Canonical Name (CNAME)"
    cname=$(run_dig -t CNAME "$domain" +short)
    print_plain_results "$cname"

    section "A Record (IPv4)"
    values=$(run_dig -t A "$domain" +short)
    print_plain_results "$values"

    section "A Record (www)"
    values=$(run_dig -t A "www.${domain}" +short)
    print_plain_results "$values"

    section "AAAA Record (IPv6)"
    values=$(run_dig -t AAAA "$domain" +short)
    print_plain_results "$values"
}

check_certificate() {
    local domain=$1
    local endpoint
    local -a tls_args
    local certificate
    local subject
    local issuer
    local serial
    local san
    local tls_protocol
    local tls_cipher
    local tls_info
    local not_before
    local not_after
    local issued_date
    local expiry_date
    local expiry_description

    section "TLS Certificate (HTTPS)"
    if ! command -v openssl >/dev/null 2>&1; then
        warn "OpenSSL is not installed; TLS certificate details are unavailable."
        return
    fi

    endpoint="${domain}:443"
    if [[ "$domain" == *:* ]]; then
        endpoint="[${domain}]:443"
    fi
    tls_args=(-connect "$endpoint")
    if ! is_ip_address "$domain"; then
        tls_args+=(-servername "$domain")
    fi

    if command -v timeout >/dev/null 2>&1; then
        certificate=$(printf '' | timeout "${TIMEOUT}" \
            openssl s_client "${tls_args[@]}" \
            -verify_return_error 2>/dev/null)
    else
        certificate=$(printf '' | openssl s_client \
            "${tls_args[@]}" \
            -verify_return_error 2>/dev/null)
    fi
    if [[ -z "$certificate" ]]; then
        warn "Unable to establish a verified TLS connection to ${domain}:443."
        return
    fi

    if is_ip_address "$domain"; then
        if printf '%s\n' "$certificate" | openssl x509 -noout -checkip "$domain" >/dev/null 2>&1; then
            print_certificate_property "IP address" "$domain (matches)"
        else
            print_certificate_property "IP address" "$domain (not in certificate)"
        fi
    elif printf '%s\n' "$certificate" | openssl x509 -noout -checkhost "$domain" >/dev/null 2>&1; then
        print_certificate_property "hostname" "$domain (matches)"
    else
        print_certificate_property "hostname" "$domain (does not match)"
    fi

    subject=$(printf '%s\n' "$certificate" | openssl x509 -noout -subject 2>/dev/null)
    issuer=$(printf '%s\n' "$certificate" | openssl x509 -noout -issuer 2>/dev/null)
    serial=$(printf '%s\n' "$certificate" | openssl x509 -noout -serial 2>/dev/null)
    san=$(printf '%s\n' "$certificate" |
        openssl x509 -noout -ext subjectAltName 2>/dev/null |
        sed '1d; s/^ *//; s/DNS://g; s/, */, /g')
    not_before=$(printf '%s\n' "$certificate" | openssl x509 -noout -startdate 2>/dev/null)
    not_after=$(printf '%s\n' "$certificate" | openssl x509 -noout -enddate 2>/dev/null)
    if command -v timeout >/dev/null 2>&1; then
        tls_info=$(printf '' | timeout "${TIMEOUT}" \
            openssl s_client -brief "${tls_args[@]}" \
            2>&1)
    else
        tls_info=$(printf '' | openssl s_client -brief \
            "${tls_args[@]}" 2>&1)
    fi
    tls_protocol=$(printf '%s\n' "$tls_info" |
        sed -n 's/^Protocol version: *//p; s/^ *Protocol *: *//p' | head -n 1)
    tls_cipher=$(printf '%s\n' "$tls_info" |
        sed -n 's/^Ciphersuite: *//p; s/^ *Cipher *: *//p' | head -n 1)

    subject=${subject#subject=}
    issuer=${issuer#issuer=}
    serial=${serial#serial=}
    not_before=${not_before#notBefore=}
    not_after=${not_after#notAfter=}

    [[ -n "$subject" ]] && print_certificate_property "subject" "$subject"
    [[ -n "$issuer" ]] && print_certificate_property "issuer" "$issuer"
    [[ -n "$serial" ]] && print_certificate_property "serial" "$serial"
    [[ -n "$san" ]] && print_certificate_property "SAN" "$san"
    [[ -n "$tls_protocol" ]] && print_certificate_property "protocol" "$tls_protocol"
    [[ -n "$tls_cipher" ]] && print_certificate_property "cipher" "$tls_cipher"

    if [[ -n "$not_before" ]]; then
        issued_date=$(format_certificate_date "$not_before")
        [[ -n "$issued_date" ]] && print_certificate_property "issued" "$issued_date"
    fi

    if [[ -n "$not_after" ]]; then
        expiry_date=$(format_certificate_date "$not_after")
        expiry_description=$(describe_certificate_expiry "$not_after")
        if [[ -n "$expiry_date" ]]; then
            print_certificate_property "expires" "$expiry_date ($expiry_description)"
        else
            print_certificate_property "expires" "$expiry_description"
        fi
    fi
}

check_all_records() {
    local domain=$1
    local values

    section "Nameservers (NS)"
    values=$(run_dig -t NS "$domain" +short)
    print_results "NS" "$values"

    section "Mail Servers (MX)"
    values=$(run_dig -t MX "$domain" +short)
    print_results "MX" "$values"

    section "SPF Records (TXT)"
    values=$(run_dig -t TXT "$domain" +short)
    print_results "TXT" "$values"

    section "DMARC Records (TXT)"
    values=$(run_dig -t TXT "_dmarc.${domain}" +short)
    print_results "TXT" "$values"

    section "CAA Records"
    values=$(run_dig -t CAA "$domain" +short)
    print_results "CAA" "$values"

    section "SOA Record"
    values=$(run_dig -t SOA "$domain" +short)
    print_plain_results "$values"

    section "DNSSEC (DNSKEY)"
    values=$(run_dig -t DNSKEY "$domain" +short)
    print_plain_results "$values"

    section "MTA-STS"
    values=$(run_dig -t TXT "_mta-sts.${domain}" +short)
    print_results "TXT" "$values"

    section "TLS Reporting"
    values=$(run_dig -t TXT "_smtp._tls.${domain}" +short)
    print_results "TXT" "$values"
}

check_redirects() {
    local domain=$1
    local target
    local result
    local headers
    local status

    section "Redirects (HTTP)"
    if ! command -v curl >/dev/null 2>&1; then
        warn "curl is not installed; redirect checks are unavailable."
        return
    fi

    for target in "https://${domain}" "https://www.${domain}"; do
        printf '  (start) %s\n' "$target"
        result=$(curl --fail --location --max-time "$TIMEOUT" --silent --show-error \
            --head --write-out '  (final URL) %{url_effective}\n  (HTTP status) %{http_code}\n' \
            --output /dev/null "$target" 2>&1)
        status=$?
        if ((status == 0)); then
            printf '%s\n' "$result"
            headers=$(curl --location --max-time "$TIMEOUT" --silent --show-error \
                --head --dump-header - --output /dev/null "$target" 2>/dev/null)
            printf '%s\n' "$headers" |
                awk '
                    /^([^:]+):/ {
                        sub(/\r$/, "")
                        colon=index($0, ":")
                        name=substr($0, 1, colon-1)
                        value=substr($0, colon+1)
                        sub(/^ +/, "", value)
                        lower=tolower(name)
                        if (lower == "server" || lower == "strict-transport-security" ||
                            lower == "content-security-policy" || lower == "x-frame-options" ||
                            lower == "x-content-type-options" || lower == "referrer-policy") {
                            printf "  (%s) %s\n", lower, value
                        }
                    }'
        else
            warn "Could not check $target."
        fi
    done
}

domain() {
    local domain=$1
    local show_all=${2:-}

    TIMEOUT=${TIMEOUT:-$DEFAULT_TIMEOUT}
    validate_domain "$domain"
    check_records "$domain"
    check_ip_ownership "$domain"
    check_certificate "$domain"

    if [[ "$show_all" == "--all" || "$show_all" == "-a" ]]; then
        check_all_records "$domain"
        check_redirects "$domain"
    fi
}

main() {
    local show_all=false
    local domain=''

    TIMEOUT=$DEFAULT_TIMEOUT

    while (($#)); do
        case "$1" in
            -a|--all)
                show_all=true
                ;;
            -t|--timeout)
                (($# >= 2)) || die "Option $1 requires a value."
                TIMEOUT=$2
                [[ "$TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "Timeout must be a positive integer."
                shift
                ;;
            -h|--help)
                usage
                return 0
                ;;
            -*)
                die "Unknown option: $1"
                ;;
            *)
                [[ -z "$domain" ]] || die "Only one domain may be specified."
                domain=$1
                ;;
        esac
        shift
    done

    [[ -n "$domain" ]] || {
        usage >&2
        die "A domain name is required."
    }

    domain=$(normalize_domain "$domain")
    validate_domain "$domain"
    domain "$domain" "$([[ "$show_all" == true ]] && printf -- '--all')"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi