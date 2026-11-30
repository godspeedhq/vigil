# shellcheck shell=bash
#
# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
#
# Vigil file backend - bash 3.2 compatible.
#
# Merges spool events into a Prometheus text file, as node_exporter's
# textfile collector reads it (SPECIFICATION.md 15.3). The file holds the
# current value of every series: a gauge's latest value, and a count's
# running total as a counter. A pure function of the old file and the
# events. Must produce exactly the same result as Prom.ps1 -
# tests/conformance/prom holds the shared cases.
#
#   vigil_prom_merge <old .prom file, or -> <events file>...
#     Prints the new file. Events are applied in the order given, so the
#     latest gauge value wins.
#
# Naming: dots become underscores, a name or label starting with a digit
# gets a leading underscore, and counters end in _total. Labels are the
# event's tags, sorted by key, with \ and " escaped. A count whose value is
# not a whole number is written as a gauge. Series are sorted, so the same
# state always gives the same file. No timestamps: the textfile collector
# rejects them.

# A Prometheus name from a Vigil one. Result in _vp_name.
_vigil_prom_name() {
    _vp_name=${1//./_}
    case $_vp_name in [0-9]*) _vp_name=_$_vp_name ;; esac
}

# One event line as "<name>\t<labels>\t<type>\t<value>". Result in _vp_rec;
# empty for a line that is not an event.
_vigil_prom_event() {
    local epoch name value type tag key val labels='' IFS=' ' n=0 i j t
    local -a tags
    _vp_rec=''
    set -f
    # shellcheck disable=SC2086
    set -- $1
    set +f
    [ "$#" -ge 4 ] || return 0
    name=$2 value=$3 type=$4
    shift 4
    _vigil_prom_name "$name"
    name=$_vp_name
    # A whole number is digits, after one minus sign at most.
    case $type:${value#-} in
        count: | count:*[!0-9]*) type=gauge ;;
        count:*) type=counter; case $name in *_total) ;; *) name=${name}_total ;; esac ;;
        gauge:*) ;;
        *) return 0 ;;
    esac
    # Labels sorted by key, bytes not characters (vigil_prom_merge sets
    # LC_ALL=C), ties by the whole tag: as LC_ALL=C sort -t= -k1,1 orders
    # them. In bash, not sort: a process for each event made the merge slow.
    for tag in "$@"; do tags[n]=$tag; n=$((n + 1)); done
    i=1
    while [ "$i" -lt "$n" ]; do
        t=${tags[i]}
        j=$((i - 1))
        while [ "$j" -ge 0 ] && [[ ${tags[j]%%=*} > ${t%%=*} || ( ${tags[j]%%=*} == "${t%%=*}" && ${tags[j]} > $t ) ]]; do
            tags[j + 1]=${tags[j]}
            j=$((j - 1))
        done
        tags[j + 1]=$t
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "$n" ]; do
        tag=${tags[i]}
        i=$((i + 1))
        key=${tag%%=*}
        val=${tag#*=}
        case $key in [0-9]*) key=_$key ;; esac
        val=${val//\\/\\\\}
        val=${val//\"/\\\"}
        labels="$labels,$key=\"$val\""
    done
    labels=${labels#,}
    _vp_rec="$name	$labels	$type	$value"
}

vigil_prom_merge() {
    local old=$1 line name labels type value
    # Byte order here, in bash. A local is not exported, so the sort below
    # sets its own: it would otherwise sort in the machine's locale.
    local LC_ALL=C
    shift
    {
        # The old file's series first, then every event, in order.
        if [ "$old" != - ] && [ -f "$old" ]; then
            type=gauge
            while IFS= read -r line || [ -n "$line" ]; do
                case $line in
                    '# TYPE '*)
                        type=${line##* }
                        continue
                        ;;
                    '' | '#'*) continue ;;
                esac
                value=${line##* }
                line=${line% *}
                case $line in
                    *'{'*) name=${line%%\{*}; labels=${line#*\{}; labels=${labels%\}} ;;
                    *) name=$line; labels='' ;;
                esac
                # An old total is the starting point, not an increment.
                printf '%s\t%s\t%s\t%s\tbase\n' "$name" "$labels" "$type" "$value"
            done < "$old"
        fi
        for f in "$@"; do
            while IFS= read -r line || [ -n "$line" ]; do
                _vigil_prom_event "$line"
                [ -n "$_vp_rec" ] && printf '%s\tevent\n' "$_vp_rec"
            done < "$f"
        done
    } | awk -F '\t' '
        # Whole numbers are added as digit strings, never as awk numbers:
        # those are doubles, exact only up to 2^53. Prom.ps1 uses BigInteger.
        # The digits of a whole number, without sign or leading zeros.
        function digits(s) { sub(/^-/, "", s); sub(/^0+/, "", s); return s == "" ? "0" : s }
        # -1, 0 or 1 as digit string a is less than, equal to or more than b.
        function cmp(a, b) {
            if (length(a) != length(b)) return length(a) < length(b) ? -1 : 1
            return ("x" a) < ("x" b) ? -1 : (("x" a) > ("x" b) ? 1 : 0)
        }
        # a + b, or a - b with a >= b, for digit strings.
        function addsub(a, b, sign,   r, c, i, j, d) {
            r = ""; c = 0
            for (i = length(a); i >= 1; i--) {
                j = i - length(a) + length(b)
                d = substr(a, i, 1) + sign * (j >= 1 ? substr(b, j, 1) : 0) + c
                c = d < 0 ? -1 : (d > 9 ? 1 : 0)
                r = (d - 10 * c) r
            }
            if (c > 0) r = c r
            return digits(r)
        }
        function add(a, b,   na, nb, r) {
            na = a ~ /^-/; nb = b ~ /^-/
            a = digits(a); b = digits(b)
            if (na == nb) { r = cmp(a, b) < 0 ? addsub(b, a, 1) : addsub(a, b, 1) }
            else if (cmp(a, b) >= 0) { r = addsub(a, b, -1) }
            else { r = addsub(b, a, -1); na = nb }
            return (na && r != "0" ? "-" : "") r
        }
        # Aggregate per series: a counter sums, a gauge keeps its latest value.
        # A counter that does not hold a whole number (only an edited file
        # can give it one) starts again from the count.
        {
            key = $1 "\t" $2
            if (!(key in type)) { order[++n] = key; type[key] = $3 }
            if ($3 == "counter" && $5 == "event" && (key in value) && value[key] ~ /^-?[0-9]+$/) {
                value[key] = add(value[key], $4)
            } else {
                value[key] = $4
            }
        }
        # "-" stands for no labels: bash read collapses consecutive tabs.
        END {
            for (i = 1; i <= n; i++) {
                split(order[i], k, "\t")
                print k[1] "\t" (k[2] == "" ? "-" : k[2]) "\t" type[order[i]] "\t" value[order[i]]
            }
        }
    ' | LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k2,2 | {
        local last=''
        while IFS="$(printf '\t')" read -r name labels type value; do
            if [ "$name" != "$last" ]; then
                printf '# TYPE %s %s\n' "$name" "$type"
                last=$name
            fi
            if [ "$labels" != - ]; then
                printf '%s{%s} %s\n' "$name" "$labels" "$value"
            else
                printf '%s %s\n' "$name" "$value"
            fi
        done
    }
}
