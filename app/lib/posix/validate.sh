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
# Vigil configuration validation - bash 3.2 compatible.
#
# Checks the result of vigil_config_parse against SPECIFICATION.md 6 and
# 16.3. It is a pure function of the parsed entries: it never touches the
# filesystem or the environment (pre-flight does that). It must produce
# exactly the same records as Validate.ps1 - tests/conformance/validate holds
# the shared cases.
#
# Records, in order, as parallel arrays:
#   VIGIL_VAL_KIND[i]  ERROR (whole config rejected), INVALID (only that job
#                      is skipped) or WARN
#   VIGIL_VAL_JOB[i]   the job id for INVALID, otherwise empty
#   VIGIL_VAL_LINE[i]  line number (a section header line for missing keys)
#   VIGIL_VAL_CODE[i]  error code
#   VIGIL_VAL_MSG[i]   message; never contains a credential value
#
# Order: sections in file order; within a section its entries in file order,
# then the section-level checks. At most one record per entry.
#
# Requires config.sh. bash 3.2: no associative arrays - name sets are
# newline-delimited strings, matched with case.
#
# Core: what a cron expression may be (7.10, E_CRON) is part of the cron
# model, verification/vigil-lean/Vigil/Cron.lean. A change to it is checked
# against the model by hand; a change to what it promises changes the model in
# the same pull request (CONTRIBUTING.md, "The core").

# Every backend type the specification names (15.3), sent to yet or not: a
# configuration naming one Vigil cannot send to yet is still valid, and its
# events are counted as dropped. Sets are newline-delimited strings, matched
# with case, since bash 3.2 has no associative arrays.
VIGIL_BACKEND_TYPES=$'\nfile\ndatadog\notel\nprometheus\nvictoriametrics\ninfluxdb\nsplunk\ngraphite\nstatsd\nelasticsearch\nopensearch\nazuremonitor\ncloudwatch\ngcp\nnewrelic\ndynatrace\nwebhook\nfeed\n'
# Tags Vigil sets itself (14.6), so a configured tag can never collide with
# one of them.
VIGIL_RESERVED_TAGS=$'\nhost\nos\ninstance\njob\nlabel\nuom\nexit_code\n'

# The same patterns as Validate.ps1, character for character: the conformance
# suite holds both to the same answer for every case.
_vigil_val_re_dur='^[0-9]{1,6}[smhd]$'
_vigil_val_re_zero_dur='^0+[smhd]$'
_vigil_val_re_int='^[0-9]{1,6}$'
_vigil_val_re_zero='^0+$'
_vigil_val_re_name='^[A-Za-z0-9_.-]+$'
_vigil_val_re_metric='^[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)*$'
# A release number: x.y.z, with an optional suffix such as -rc1 (18.11).
_vigil_val_re_release='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$'
_vigil_val_re_time='^([01][0-9]|2[0-3]):[0-5][0-9]$'
_vigil_val_re_code='^([0-9]{1,3})(-([0-9]{1,3}))?$'
_vigil_val_re_envname='^[A-Za-z_][A-Za-z0-9_]*$'
_vigil_val_re_envpair='^([A-Za-z_][A-Za-z0-9_]*)=(.*)$'
_vigil_val_re_tagkey='^[a-z0-9_]+$'
_vigil_val_re_tagvalue='^[^[:space:]]+$'
_vigil_val_re_tagpair='^([a-z0-9_]+)=([^[:space:]]+)$'
_vigil_val_re_cred='^env:([A-Za-z_][A-Za-z0-9_]*)$'
_vigil_val_re_storename='^[a-z0-9_]+$'
_vigil_val_re_ext='^\.[a-z0-9_]+$'
_vigil_val_re_scp='^([A-Za-z0-9._-]+@)?[A-Za-z0-9.-]{2,}:.+$'
_vigil_val_re_sha256='^[0-9A-Fa-f]{64}$'

_vigil_val_add() {
    local i=${#VIGIL_VAL_KIND[@]}
    VIGIL_VAL_KIND[$i]=$1
    VIGIL_VAL_JOB[$i]=$2
    VIGIL_VAL_LINE[$i]=$3
    VIGIL_VAL_CODE[$i]=$4
    VIGIL_VAL_MSG[$i]=$5
}

# Reports against the current section: INVALID inside a job, ERROR elsewhere.
_vigil_val_report() {
    if [ -n "$_vv_job" ]; then
        _vigil_val_add INVALID "$_vv_job" "$1" "$2" "$3"
    else
        _vigil_val_add ERROR '' "$1" "$2" "$3"
    fi
}

# Splits a comma-separated value into _vv_items, each item trimmed.
_vigil_val_split() {
    local rest=$1
    _vv_items=()
    while :; do
        _vigil_cfg_trim "${rest%%,*}"
        _vv_items[${#_vv_items[@]}]=$_vigil_cfg_trimmed
        case $rest in
            *,*) rest=${rest#*,} ;;
            *) break ;;
        esac
    done
}

# Sets _vv_type and _vv_list (1 = repeatable) for a key in a section kind.
# An empty _vv_type means the key is unknown there.
# The type decides how _vigil_val_check reads the value. Some are worth a word:
# path is not checked at all, because validation never reads the filesystem
# (precheck does); srcpath is a path inside a source; credential must be a
# reference, never the secret itself; job_only marks keys [defaults] may not
# set, because they make no sense shared.
_vigil_val_keytype() {
    _vv_type=''
    _vv_list=0
    case $1:$2 in
        vigil:config_source) _vv_type=source_ref ;;
        vigil:config_file) _vv_type=srcpath ;;
        vigil:instance) _vv_type=name ;;
        vigil:state_dir) _vv_type=path ;;
        vigil:version) _vv_type=release ;;
        vigil:release_url) _vv_type=log_url ;;
        vigil:release_path) _vv_type=release_path ;;
        vigil:release_header_name) _vv_type=header_name ;;
        vigil:release_header_value) _vv_type=credential ;;
        scheduler:tick) _vv_type=dur ;;
        scheduler:late_start_window) _vv_type=dur0 ;;
        log:dir) _vv_type=path ;;
        log:stdout) _vv_type=bool ;;
        log:retain_days | log:max_file_mb) _vv_type=int1 ;;
        spool:dir) _vv_type=path ;;
        spool:max_mb) _vv_type=int1 ;;
        spool:when_full) _vv_type=when_full ;;
        spool:max_age) _vv_type=dur0 ;;
        log_forward:enabled) _vv_type=bool ;;
        log_forward:destination) _vv_type=destination_ref ;;
        log_forward:include) _vv_type=log_include ;;
        log_forward:check_every) _vv_type=dur ;;
        log_forward:batch_lines | log_forward:batch_kb | log_forward:max_pending_mb) _vv_type=int1 ;;
        log_destination:type) _vv_type=log_dest_type ;;
        log_destination:endpoint) _vv_type=log_url ;;
        log_destination:timeout) _vv_type=dur ;;
        log_destination:header_name) _vv_type=text ;;
        log_destination:header_value | log_destination:token | log_destination:api_key) _vv_type=credential ;;
        secret_store:type) _vv_type=store_type ;;
        secret_store:command) _vv_type=path ;;
        secret_store:arg) _vv_type=arg; _vv_list=1 ;;
        secret_store:vault | secret_store:url | secret_store:authority | secret_store:endpoint) _vv_type=https_url ;;
        secret_store:ca_file) _vv_type=path ;;
        secret_store:auth) _vv_type=store_auth ;;
        secret_store:client) _vv_type=store_client ;;
        secret_store:mount | secret_store:field | secret_store:region | secret_store:project | \
        secret_store:tenant_id | secret_store:client_id | secret_store:role_id | secret_store:access_key_id) _vv_type=text ;;
        secret_store:client_secret | secret_store:token | secret_store:secret_id | \
        secret_store:secret_access_key | secret_store:service_account_key) _vv_type=credential ;;
        secret_store:timeout) _vv_type=dur ;;
        runner:command) _vv_type=path ;;
        runner:arg) _vv_type=arg; _vv_list=1 ;;
        runner:env) _vv_type=envpair; _vv_list=1 ;;
        runner:secret) _vv_type=secretpair; _vv_list=1 ;;
        runner:require_env) _vv_type=envnames; _vv_list=1 ;;
        backend:type) _vv_type=backend_type ;;
        backend:enabled) _vv_type=bool ;;
        backend:timeout) _vv_type=dur ;;
        backend:header_name) _vv_type=header_name ;;
        # Any backend key that looks like a credential is treated as one, so a key
        # added for a new backend is protected without anyone remembering to list it.
        backend:username | backend:password | backend:token | backend:api_key | \
        backend:api_token | backend:api_key_id | backend:header_value | \
        backend:access_key_id | backend:client_id | backend:tenant_id | \
        backend:*_secret | backend:*_key | backend:*_token | backend:*_password)
            _vv_type=credential ;;
        backend:*) _vv_type=text ;;
        source:type) _vv_type=source_type ;;
        source:path) _vv_type=path ;;
        source:url) _vv_type=url ;;
        source:host | source:user | source:ref | source:header_name) _vv_type=text ;;
        source:port) _vv_type=port ;;
        source:check_every | source:timeout) _vv_type=dur ;;
        source:header_value) _vv_type=credential ;;
        defaults:file | defaults:source | defaults:sha256 | \
        defaults:arg | defaults:metric_name | defaults:run_every | \
        defaults:run_at | defaults:run_on_days | defaults:cron | defaults:runner | defaults:tag | \
        defaults:env | defaults:secret | defaults:require_env)
            _vv_type=job_only ;;
        job:file)
            # Inside a source, file is a relative path in that source.
            if [ -n "$_vv_jsource" ]; then _vv_type=srcpath; else _vv_type=path; fi
            ;;
        job:source) _vv_type=source_ref ;;
        job:sha256) _vv_type=sha256 ;;
        job:* | defaults:*)
            case $2 in
                file | working_dir) _vv_type=path ;;
                runner) _vv_type=runner_ref ;;
                arg) _vv_type=arg; _vv_list=1 ;;
                metric_name) _vv_type=metric ;;
                run_every | max_runtime) _vv_type=dur ;;
                run_at) _vv_type=times ;;
                run_on_days) _vv_type=days ;;
                cron) _vv_type=cron ;;
                grace | late_start_window) _vv_type=dur0 ;;
                overlap) _vv_type=overlap ;;
                exit_codes) _vv_type=exit_codes ;;
                enabled) _vv_type=bool ;;
                on_uncertain) _vv_type=on_uncertain ;;
                backends) _vv_type=backend_refs ;;
                tag) _vv_type=tagpair; _vv_list=1 ;;
                env) _vv_type=envpair; _vv_list=1 ;;
                secret) _vv_type=secretpair; _vv_list=1 ;;
                require_env) _vv_type=envnames; _vv_list=1 ;;
                log_retain_days) _vv_type=int1 ;;
                forward_output) _vv_type=bool ;;
            esac
            ;;
    esac
}

# Checks secret reference $2 of key $1 (6.5): env:NAME, secret:NAME or, when
# $3 is 1, store:STORE/NAME. Sets _vv_code/_vv_msg; never shows the value.
_vigil_val_secret_ref() {
    local key=$1 value=$2 rest store
    case $value in
        env:*)
            if ! [[ $value =~ $_vigil_val_re_cred ]]; then
                _vv_code=E_ENV_NAME
                _vv_msg="'$key' must be env:NAME with a valid variable name"
            fi
            ;;
        secret:*)
            if ! [[ ${value#secret:} =~ $_vigil_val_re_envname ]]; then
                _vv_code=E_SECRET_REF
                _vv_msg="'$key' must be secret:NAME with a valid name"
            fi
            ;;
        store:*)
            if [ "$3" -eq 0 ]; then
                _vv_code=E_SECRET_REF
                _vv_msg="'$key' of a secret store must be env: or secret:, never another store"
                return
            fi
            rest=${value#store:}
            store=${rest%%/*}
            if [ "$store" = "$rest" ] || [ -z "${rest#*/}" ] || ! [[ $store =~ $_vigil_val_re_storename ]]; then
                _vv_code=E_SECRET_REF
                _vv_msg="'$key' must be store:STORE/NAME"
                return
            fi
            case $_vv_stores in
                *$'\n'"$store"$'\n'*) ;;
                *) _vv_code=E_SECRET_STORE_UNKNOWN; _vv_msg="no [secret_store.$store] section" ;;
            esac
            ;;
        *)
            # Never echo the value: it may be a pasted secret.
            _vv_code=E_SECRET_RAW
            _vv_msg="'$key' must be an env:, secret: or store: reference; the value is not shown"
            ;;
    esac
}

# Whether key $2 applies to a secret store of type $1 (6.5.3).
_vigil_val_store_key() {
    case $2 in
        type | timeout) return 0 ;;
    esac
    case $1:$2 in
        helper:command | helper:arg | \
        azure_keyvault:vault | azure_keyvault:auth | azure_keyvault:tenant_id | \
        azure_keyvault:client_id | azure_keyvault:client_secret | \
        azure_keyvault:authority | azure_keyvault:ca_file | azure_keyvault:client | \
        hashicorp_vault:url | hashicorp_vault:mount | hashicorp_vault:field | hashicorp_vault:auth | \
        hashicorp_vault:token | hashicorp_vault:role_id | hashicorp_vault:secret_id | hashicorp_vault:ca_file | \
        aws_secrets_manager:region | aws_secrets_manager:auth | aws_secrets_manager:field | \
        aws_secrets_manager:endpoint | aws_secrets_manager:ca_file | aws_secrets_manager:client | \
        aws_secrets_manager:access_key_id | aws_secrets_manager:secret_access_key | \
        gcp_secret_manager:project | gcp_secret_manager:auth | gcp_secret_manager:service_account_key | \
        gcp_secret_manager:endpoint | gcp_secret_manager:ca_file | gcp_secret_manager:client) return 0 ;;
    esac
    return 1
}

# Whether key $2 applies to a source of type $1 (spec 6.9).
_vigil_val_source_key() {
    case $2 in
        type | check_every | timeout) return 0 ;;
    esac
    case $1:$2 in
        local:path | git:url | git:ref | https:url | https:header_name | https:header_value | \
        sftp:host | sftp:port | sftp:user | sftp:path) return 0 ;;
    esac
    return 1
}

# The type of source $1, or empty when it is not defined or its type is not
# valid. Sets _vv_found (1 when the source is defined) and _vv_srctype.
_vigil_val_source_type() {
    local i=0
    _vv_found=0
    _vv_srctype=''
    while [ "$i" -lt "${#_vv_src_names[@]}" ]; do
        if [ "${_vv_src_names[$i]}" = "$1" ]; then
            _vv_found=1
            _vv_srctype=${_vv_src_types[$i]}
            return 0
        fi
        i=$((i + 1))
    done
}

# The first value of key $2 in section index $1, or empty. Result in _vv_first.
_vigil_val_first() {
    local i=${VIGIL_CFG_SEC_FIRST[$1]} end
    end=$((i + VIGIL_CFG_SEC_COUNT[$1]))
    _vv_first=''
    while [ "$i" -lt "$end" ]; do
        if [ "${VIGIL_CFG_KEY[$i]}" = "$2" ]; then
            _vv_first=${VIGIL_CFG_VALUE[$i]}
            return 0
        fi
        i=$((i + 1))
    done
}

# Checks the authority of a URL (after the scheme) for a host and for
# credentials. Sets _vv_code/_vv_msg; never shows the URL.
_vigil_val_authority() {
    local auth=${1%%/*}
    if [ -z "$auth" ]; then
        _vv_code=E_URL
        _vv_msg="'url' has no host"
        return
    fi
    case $2:$auth in
        https:*@* | ssh:*:*@*)
            _vv_code=E_URL
            _vv_msg="'url' must not contain credentials; the value is not shown"
            ;;
    esac
}

# Checks one value. Sets _vv_code/_vv_msg (empty when valid) and, for
# backend_refs, _vv_warn to the first disabled backend named.
_vigil_val_check() {
    local type=$1 key=$2 value=$3 item lo hi
    _vv_code=''
    _vv_msg=''
    _vv_warn=''

    # Arguments may be empty: some tools take an empty argument (spec 6.4).
    if [ -z "$value" ] && [ "$type" != arg ]; then
        _vv_code=E_VALUE_EMPTY
        _vv_msg="'$key' has no value"
        return
    fi

    case $type in
        text | path | arg) ;;
        dur | dur0)
            if ! [[ $value =~ $_vigil_val_re_dur ]]; then
                _vv_code=E_DURATION
                _vv_msg="'$key' must be a duration such as 30s, 5m, 2h or 7d: $value"
            elif [ "$type" = dur ] && [[ $value =~ $_vigil_val_re_zero_dur ]]; then
                _vv_code=E_DURATION
                _vv_msg="'$key' must be greater than zero"
            fi
            ;;
        feed_entries)
            if ! [[ $value =~ $_vigil_val_re_int ]] || [[ $value =~ $_vigil_val_re_zero ]] || [ "$((10#$value))" -gt 1000 ]; then
                _vv_code=E_INTEGER
                _vv_msg="'$key' must be a whole number from 1 to 1000: $value"
            fi
            ;;
        int | int1)
            if ! [[ $value =~ $_vigil_val_re_int ]]; then
                _vv_code=E_INTEGER
                _vv_msg="'$key' must be a whole number: $value"
            elif [ "$type" = int1 ] && [[ $value =~ $_vigil_val_re_zero ]]; then
                _vv_code=E_INTEGER
                _vv_msg="'$key' must be at least 1"
            fi
            ;;
        bool)
            case $value in
                true | false) ;;
                *) _vv_code=E_BOOLEAN; _vv_msg="'$key' must be true or false: $value" ;;
            esac
            ;;
        name)
            if ! [[ $value =~ $_vigil_val_re_name ]]; then
                _vv_code=E_NAME
                _vv_msg="'$key' may contain only letters, digits, '_', '.' and '-': $value"
            fi
            ;;
        release)
            if ! [[ $value =~ $_vigil_val_re_release ]]; then
                _vv_code=E_VERSION
                _vv_msg="'$key' must be a release number such as 0.3.1: $value"
            fi
            ;;
        metric)
            if ! [[ $value =~ $_vigil_val_re_metric ]]; then
                _vv_code=E_METRIC_NAME
                _vv_msg="'$key' must be dotted words of letters, digits and '_': $value"
            fi
            ;;
        cron)
            if ! vigil_cron_parse "$value"; then
                _vv_code=E_CRON
                _vv_msg="'$key' $_vc_error"
            fi
            ;;
        times)
            _vigil_val_split "$value"
            for item in "${_vv_items[@]}"; do
                if ! [[ $item =~ $_vigil_val_re_time ]]; then
                    _vv_code=E_TIME
                    _vv_msg="'$key' times must be HH:MM, 24-hour: '$item'"
                    return
                fi
            done
            ;;
        days)
            _vigil_val_split "$value"
            for item in "${_vv_items[@]}"; do
                case $item in
                    [Mm][Oo][Nn] | [Tt][Uu][Ee] | [Ww][Ee][Dd] | [Tt][Hh][Uu] | \
                    [Ff][Rr][Ii] | [Ss][Aa][Tt] | [Ss][Uu][Nn]) ;;
                    *)
                        _vv_code=E_DAY
                        _vv_msg="'$key' days must be mon, tue, wed, thu, fri, sat or sun: '$item'"
                        return
                        ;;
                esac
            done
            ;;
        exit_codes)
            case $value in
                standard | nagios) return ;;
            esac
            _vigil_val_split "$value"
            for item in "${_vv_items[@]}"; do
                if [[ $item =~ $_vigil_val_re_code ]]; then
                    lo=$((10#${BASH_REMATCH[1]}))
                    hi=$lo
                    if [ -n "${BASH_REMATCH[3]}" ]; then
                        hi=$((10#${BASH_REMATCH[3]}))
                    fi
                    if [ "$lo" -le 255 ] && [ "$hi" -le 255 ] && [ "$lo" -le "$hi" ]; then
                        continue
                    fi
                fi
                _vv_code=E_EXIT_CODES
                _vv_msg="'$key' must be standard, nagios or a list of codes 0-255 such as 0,1 or 0-7: '$item'"
                return
            done
            ;;
        overlap)
            case $value in
                skip | queue_one) ;;
                *) _vv_code=E_ENUM; _vv_msg="'$key' must be skip or queue_one: $value" ;;
            esac
            ;;
        on_uncertain)
            case $value in
                wait | replace | manual) ;;
                *) _vv_code=E_ENUM; _vv_msg="'$key' must be wait, replace or manual: $value" ;;
            esac
            ;;
        when_full)
            case $value in
                drop_oldest | drop_newest) ;;
                *) _vv_code=E_ENUM; _vv_msg="'$key' must be drop_oldest or drop_newest: $value" ;;
            esac
            ;;
        backend_type)
            case $VIGIL_BACKEND_TYPES in
                *$'\n'"$value"$'\n'*) ;;
                *) _vv_code=E_BACKEND_TYPE; _vv_msg="unknown backend type: $value" ;;
            esac
            ;;
        destination_ref)
            case $_vv_destinations in
                *$'\n'"$value"$'\n'*) ;;
                *) _vv_code=E_DESTINATION_UNKNOWN; _vv_msg="no [log_destination.$value] section" ;;
            esac
            ;;
        log_include)
            _vigil_val_split "$value"
            for item in "${_vv_items[@]}"; do
                case $item in
                    supervisor | run | stdout | stderr) ;;
                    *)
                        _vv_code=E_ENUM
                        _vv_msg="'$key' items must be supervisor, run, stdout or stderr: '$item'"
                        return
                        ;;
                esac
            done
            ;;
        log_dest_type)
            case $value in
                otel | splunk | datadog) ;;
                *) _vv_code=E_ENUM; _vv_msg="'$key' must be otel, splunk or datadog: $value" ;;
            esac
            ;;
        https_url)
            # The URL itself is never shown, since a mistaken one may carry a password.
            case $value in
                https://*) _vigil_val_authority "${value#https://}" https ;;
                *) _vv_code=E_URL; _vv_msg="'$key' must start with https://" ;;
            esac
            ;;
        log_url)
            # As https_url, with plain http to this host, as for a metrics
            # backend (15.3).
            case $value in
                https://*) _vigil_val_authority "${value#https://}" https ;;
                http://localhost | http://localhost[:/]* | http://127.0.0.1 | http://127.0.0.1[:/]* | 'http://[::1]' | 'http://[::1]'[:/]*)
                    _vigil_val_authority "${value#http://}" https ;;
                *) _vv_code=E_URL; _vv_msg="'$key' must start with https://" ;;
            esac
            ;;
        webhook_url)
            # A URL as log_url, or an env:, secret: or store: reference to one.
            case $value in
                https://*) _vigil_val_authority "${value#https://}" https ;;
                http://localhost | http://localhost[:/]* | http://127.0.0.1 | http://127.0.0.1[:/]* | 'http://[::1]' | 'http://[::1]'[:/]*)
                    _vigil_val_authority "${value#http://}" https ;;
                http://*) _vv_code=E_URL; _vv_msg="'$key' must start with https://" ;;
                *) _vigil_val_secret_ref "$key" "$value" 1 ;;
            esac
            ;;
        runner_ref)
            case $_vv_runners in
                *$'\n'"$value"$'\n'*) ;;
                *) _vv_code=E_RUNNER_UNKNOWN; _vv_msg="no [runner.$value] section" ;;
            esac
            ;;
        backend_refs)
            _vigil_val_split "$value"
            for item in "${_vv_items[@]}"; do
                case $_vv_backends in
                    *$'\n'"$item"$'\n'*) ;;
                    *)
                        _vv_code=E_BACKEND_UNKNOWN
                        _vv_msg="no [backend.$item] section"
                        return
                        ;;
                esac
                if [ -z "$_vv_warn" ]; then
                    case $_vv_disabled in
                        *$'\n'"$item"$'\n'*) _vv_warn=$item ;;
                    esac
                fi
            done
            ;;
        tagpair)
            if ! [[ $value =~ $_vigil_val_re_tagpair ]]; then
                _vv_code=E_TAG_SYNTAX
                _vv_msg="'$key' must be key=value with a lowercase key and no spaces: $value"
                return
            fi
            case $VIGIL_RESERVED_TAGS in
                *$'\n'"${BASH_REMATCH[1]}"$'\n'*)
                    _vv_code=E_TAG_RESERVED
                    _vv_msg="tag '${BASH_REMATCH[1]}' is set by Vigil and cannot be declared"
                    ;;
            esac
            ;;
        envpair)
            if ! [[ $value =~ $_vigil_val_re_envpair ]]; then
                _vv_code=E_ENV_SYNTAX
                _vv_msg="'$key' must be NAME=value"
                return
            fi
            case ${BASH_REMATCH[2]} in
                env:*)
                    _vv_code=E_ENV_LITERAL
                    _vv_msg="'$key' values are literal; the job already inherits ${BASH_REMATCH[2]#env:} from the service environment"
                    ;;
                secret:* | store:*)
                    _vv_code=E_ENV_LITERAL
                    _vv_msg="'$key' values are literal and never secrets; use secret = NAME=<reference>"
                    ;;
            esac
            ;;
        envnames)
            _vigil_val_split "$value"
            for item in "${_vv_items[@]}"; do
                if ! [[ $item =~ $_vigil_val_re_envname ]]; then
                    _vv_code=E_ENV_NAME
                    _vv_msg="'$key' must list environment variable names: '$item'"
                    return
                fi
            done
            ;;
        source_type)
            case $value in
                local | git | https | sftp) ;;
                *) _vv_code=E_ENUM; _vv_msg="'$key' must be local, git, https or sftp: $value" ;;
            esac
            ;;
        port)
            if ! [[ $value =~ $_vigil_val_re_int ]] || [ $((10#$value)) -lt 1 ] || [ $((10#$value)) -gt 65535 ]; then
                _vv_code=E_INTEGER
                _vv_msg="'$key' must be a port number from 1 to 65535: $value"
            fi
            ;;
        url)
            # Checked against the source's type; the URL itself is never
            # shown, since a mistaken one may carry a password.
            # Plain http only to this host, as for a metrics backend (15.3).
            case $_vv_stype in
                https)
                    case $value in
                        https://*) _vigil_val_authority "${value#https://}" https ;;
                        http://localhost | http://localhost[:/]* | http://127.0.0.1 | http://127.0.0.1[:/]* | 'http://[::1]' | 'http://[::1]'[:/]*)
                            _vigil_val_authority "${value#http://}" https ;;
                        *) _vv_code=E_URL; _vv_msg="the 'url' of an https source must start with https://" ;;
                    esac
                    ;;
                git)
                    case $value in
                        https://*) _vigil_val_authority "${value#https://}" https ;;
                        http://localhost | http://localhost[:/]* | http://127.0.0.1 | http://127.0.0.1[:/]* | 'http://[::1]' | 'http://[::1]'[:/]*)
                            _vigil_val_authority "${value#http://}" https ;;
                        ssh://*) _vigil_val_authority "${value#ssh://}" ssh ;;
                        *://*) _vv_code=E_URL; _vv_msg="a git 'url' must be https://, ssh:// or user@host:path" ;;
                        *)
                            if ! [[ $value =~ $_vigil_val_re_scp ]]; then
                                _vv_code=E_URL
                                _vv_msg="a git 'url' must be https://, ssh:// or user@host:path"
                            fi
                            ;;
                    esac
                    ;;
            esac
            ;;
        # A folder of releases (18.7): absolute, in the form of any platform,
        # since one configuration may be fetched by all three. Whether it is
        # there is found out when it is read.
        release_path)
            case $value in
                /* | \\\\?* | [A-Za-z]:[\\/]*) ;;
                *)
                    _vv_code=E_RELEASE_PATH
                    _vv_msg="'$key' must be an absolute path (/..., \\\\server\\share\\... or C:\\...): $value"
                    ;;
            esac
            ;;
        # The name of the header a release_url is asked with (18.7).
        header_name)
            case $value in
                *[!A-Za-z0-9-]*)
                    _vv_code=E_RELEASE_HEADER
                    _vv_msg="'$key' must be a header name (letters, digits and -): $value"
                    ;;
            esac
            ;;
        # Kept inside the source: no absolute path, drive letter, backslash or ..
        # segment, so a fetched configuration can never point at a file outside the
        # tree it came with.
        srcpath)
            case $value in
                /* | *\\* | [A-Za-z]:*) _vv_code=E_SOURCE_PATH ;;
            esac
            case /$value/ in
                */../*) _vv_code=E_SOURCE_PATH ;;
            esac
            if [ -n "$_vv_code" ]; then
                _vv_msg="'$key' must be a relative path inside the source, with / separators and no .. segments: $value"
            fi
            ;;
        source_ref)
            _vigil_val_source_type "$value"
            if [ "$_vv_found" -eq 0 ]; then
                _vv_code=E_SOURCE_UNKNOWN
                _vv_msg="no [source.$value] section"
            fi
            ;;
        sha256)
            if ! [[ $value =~ $_vigil_val_re_sha256 ]]; then
                _vv_code=E_SHA256
                _vv_msg="'$key' must be 64 hexadecimal digits"
            fi
            ;;
        credential)
            # A secret store's own credentials cannot come from a store.
            if [ "$_vv_kind" = secret_store ]; then
                _vigil_val_secret_ref "$key" "$value" 0
            else
                _vigil_val_secret_ref "$key" "$value" 1
            fi
            ;;
        secretpair)
            if ! [[ $value =~ $_vigil_val_re_envpair ]]; then
                _vv_code=E_ENV_SYNTAX
                _vv_msg="'$key' must be NAME=<env:, secret: or store: reference>"
                return
            fi
            _vigil_val_secret_ref "$key" "${BASH_REMATCH[2]}" 1
            ;;
        store_type)
            case $value in
                helper | azure_keyvault | hashicorp_vault | aws_secrets_manager | gcp_secret_manager) ;;
                *) _vv_code=E_ENUM; _vv_msg="'$key' must be helper, azure_keyvault, hashicorp_vault, aws_secrets_manager or gcp_secret_manager: $value" ;;
            esac
            ;;
        store_auth)
            case $_vv_sstype:$value in
                azure_keyvault:managed_identity | azure_keyvault:service_principal | \
                hashicorp_vault:token | hashicorp_vault:approle | \
                aws_secrets_manager:instance_profile | aws_secrets_manager:access_keys | \
                gcp_secret_manager:metadata | gcp_secret_manager:service_account_key) ;;
                *) _vv_code=E_ENUM; _vv_msg="'$key' is not an authentication method of a $_vv_sstype secret store: $value" ;;
            esac
            ;;
        store_client)
            case $value in
                auto | cli | http) ;;
                *) _vv_code=E_ENUM; _vv_msg="'$key' must be auto, cli or http: $value" ;;
            esac
            ;;
    esac
}

# vigil_config_validate
# Validates the last vigil_config_parse. Returns 0 when there is no ERROR
# record (INVALID jobs and warnings do not reject the configuration).
vigil_config_validate() {
    VIGIL_VAL_KIND=()
    VIGIL_VAL_JOB=()
    VIGIL_VAL_LINE=()
    VIGIL_VAL_CODE=()
    VIGIL_VAL_MSG=()

    local LC_ALL=C
    local nl=$'\n'
    local count=${#VIGIL_CFG_KEY[@]}
    local s si e name sline kind sub key value line seen req auth pointer=''
    local has_file has_every has_at has_days has_cron cron_line cron_value has_command has_type has_sha256 has_endpoint btype
    local has_config_file has_release_url has_release_path has_release_hname has_release_hvalue i n
    local tag_keys env_names

    # Names that references may point at, and each source's type (empty
    # when not valid).
    # Two passes. This one collects every name a reference may point at, so a job
    # can name a runner or backend defined further down the file.
    _vv_runners=$nl
    _vv_backends=$nl
    _vv_destinations=$nl
    _vv_stores=$nl
    _vv_disabled=$nl
    _vv_src_names=()
    _vv_src_types=()
    s=0
    while [ "$s" -lt "${#VIGIL_CFG_SEC_NAME[@]}" ]; do
        name=${VIGIL_CFG_SEC_NAME[$s]}
        case $name in
            runner.*) _vv_runners="$_vv_runners${name#runner.}$nl" ;;
            backend.*) _vv_backends="$_vv_backends${name#backend.}$nl" ;;
            log_destination.*) _vv_destinations="$_vv_destinations${name#log_destination.}$nl" ;;
            secret_store.*) _vv_stores="$_vv_stores${name#secret_store.}$nl" ;;
            vigil)
                # A config_source makes this file a pointer to the real one.
                _vigil_val_first "$s" config_source
                pointer=$_vv_first
                ;;
            source.*)
                _vigil_val_first "$s" type
                case $_vv_first in
                    local | git | https | sftp) ;;
                    *) _vv_first='' ;;
                esac
                _vv_src_names[${#_vv_src_names[@]}]=${name#source.}
                _vv_src_types[${#_vv_src_types[@]}]=$_vv_first
                ;;
        esac
        s=$((s + 1))
    done
    e=0
    # Disabled backends: naming one is allowed, with a warning, so a backend can be
    # switched off without editing every job that uses it.
    while [ "$e" -lt "$count" ]; do
        case ${VIGIL_CFG_SECTION[$e]} in
            backend.*)
                if [ "${VIGIL_CFG_KEY[$e]}" = enabled ] && [ "${VIGIL_CFG_VALUE[$e]}" = false ]; then
                    _vv_disabled="$_vv_disabled${VIGIL_CFG_SECTION[$e]#backend.}$nl"
                fi
                ;;
        esac
        e=$((e + 1))
    done

    e=0
    s=0
    while [ "$s" -lt "${#VIGIL_CFG_SEC_NAME[@]}" ]; do
        name=${VIGIL_CFG_SEC_NAME[$s]}
        # The second pass: each section in file order, its keys first, then the
        # section as a whole.
        sline=${VIGIL_CFG_SEC_LINE[$s]}
        si=$s
        s=$((s + 1))
        sub=''
        _vv_job=''
        case $name in
            vigil | scheduler | log | tags | spool | defaults | runners | log_forward) kind=$name ;;
            backend.* | runner.* | job.* | source.* | log_destination.* | secret_store.*) kind=${name%%.*}; sub=${name#*.} ;;
            *) kind='' ;;
        esac
        if [ "$kind" = job ]; then
            _vv_job=$sub
        fi

        req=ok
        if [ -z "$kind" ]; then
            _vigil_val_report "$sline" E_SECTION_UNKNOWN "unknown section [$name]"
            req=skip
        elif [ -n "$pointer" ] && [ "$kind" != vigil ] && [ "$name" != "source.$pointer" ]; then
            # A pointer file holds only where the configuration is (6.8).
            _vigil_val_report "$sline" E_POINTER_ONLY "[$name] belongs in the configuration fetched from [source.$pointer], not in this file"
            req=skip
        fi
        if [ "$req" = skip ]; then
            # The section is rejected as a whole; its keys are not checked.
            while [ "$e" -lt "$count" ] && [ "${VIGIL_CFG_SECTION[$e]}" = "$name" ]; do
                e=$((e + 1))
            done
            continue
        fi

        # What the section's keys are checked against: a job's source and
        # its type, or a source's own type.
        _vv_jsource=''
        _vv_jtype=''
        _vv_stype=''
        _vv_sstype=''
        _vv_kind=$kind
        case $kind in
            job)
                _vigil_val_first "$si" source
                _vv_jsource=$_vv_first
                if [ -n "$_vv_jsource" ]; then
                    _vigil_val_source_type "$_vv_jsource"
                    _vv_jtype=$_vv_srctype
                fi
                ;;
            secret_store)
                _vigil_val_first "$si" type
                case $_vv_first in
                    helper | azure_keyvault | hashicorp_vault | aws_secrets_manager | gcp_secret_manager) _vv_sstype=$_vv_first ;;
                esac
                ;;
            source)
                _vigil_val_first "$si" type
                case $_vv_first in
                    local | git | https | sftp) _vv_stype=$_vv_first ;;
                esac
                ;;
        esac

        seen=$nl
        tag_keys=$nl
        env_names=$nl
        has_file=0 has_every=0 has_at=0 has_days=0 has_cron=0 cron_line='' cron_value='' has_command=0 has_type=0 has_sha256=0 has_endpoint=0
        # A backend's type, by its first 'type' or its name (15.3).
        btype=''
        if [ "$kind" = backend ]; then
            _vigil_val_first "$si" type
            btype=${_vv_first:-$sub}
        fi
        has_config_file=0 has_release_url=0 has_release_path=0 has_release_hname=0 has_release_hvalue=0

        while [ "$e" -lt "$count" ] && [ "${VIGIL_CFG_SECTION[$e]}" = "$name" ]; do
            key=${VIGIL_CFG_KEY[$e]}
            value=${VIGIL_CFG_VALUE[$e]}
            line=${VIGIL_CFG_LINE[$e]}
            e=$((e + 1))

            case $key in
                file) has_file=1 ;;
                run_every) has_every=1 ;;
                run_at) has_at=1 ;;
                run_on_days) has_days=1 ;;
                cron) has_cron=1 cron_line=$line cron_value=$value ;;
                command) has_command=1 ;;
                type) has_type=1 ;;
                endpoint) has_endpoint=1 ;;
                sha256) has_sha256=1 ;;
                config_file) has_config_file=1 ;;
                release_url) has_release_url=1 ;;
                release_path) has_release_path=1 ;;
                release_header_name) has_release_hname=1 ;;
                release_header_value) has_release_hvalue=1 ;;
            esac

            case $kind in
                tags)
                    if ! [[ $key =~ $_vigil_val_re_tagkey ]]; then
                        _vigil_val_report "$line" E_TAG_SYNTAX "invalid tag key: '$key'"
                        continue
                    fi
                    case $VIGIL_RESERVED_TAGS in
                        *$nl"$key"$nl*)
                            _vigil_val_report "$line" E_TAG_RESERVED "tag '$key' is set by Vigil and cannot be declared"
                            continue
                            ;;
                    esac
                    _vv_type=tagvalue
                    _vv_list=0
                    ;;
                runners)
                    if ! [[ $key =~ $_vigil_val_re_ext ]]; then
                        _vigil_val_report "$line" E_EXTENSION "[runners] keys must be file extensions such as .sql: '$key'"
                        continue
                    fi
                    _vv_type=runner_ref
                    _vv_list=0
                    ;;
                *)
                    _vigil_val_keytype "$kind" "$key"
                    # A webhook's endpoint is its URL, or a reference to one, since
                    # a chat tool's webhook URL carries its secret (15.3).
                    [ "$btype" = webhook ] && [ "$key" = endpoint ] && _vv_type=webhook_url
                    # A feed keeps its newest entries, at most 1000 (15.3).
                    [ "$btype" = feed ] && [ "$key" = entries ] && _vv_type=feed_entries
                    ;;
            esac

            # The checks below run in order and stop at the first that fails, so a key
            # gets at most one record, and the most basic problem is the one reported.
            if [ -z "$_vv_type" ]; then
                _vigil_val_report "$line" E_KEY_UNKNOWN "unknown key '$key' in [$name]"
                continue
            fi
            if [ -n "$pointer" ] && [ "$kind" = vigil ]; then
                case $key in
                    config_source | config_file | state_dir) ;;
                    *)
                        _vigil_val_report "$line" E_POINTER_ONLY "'$key' belongs in the configuration fetched from [source.$pointer], not in this file"
                        continue
                        ;;
                esac
            fi
            if [ -n "$_vv_sstype" ] && ! _vigil_val_store_key "$_vv_sstype" "$key"; then
                _vigil_val_report "$line" E_KEY_UNKNOWN "'$key' does not apply to a $_vv_sstype secret store"
                continue
            fi
            if [ -n "$_vv_stype" ] && ! _vigil_val_source_key "$_vv_stype" "$key"; then
                _vigil_val_report "$line" E_KEY_UNKNOWN "'$key' does not apply to a $_vv_stype source"
                continue
            fi
            if [ "$_vv_type" = job_only ]; then
                _vigil_val_report "$line" E_KEY_NOT_DEFAULTABLE "'$key' must be set on each job, not in [defaults]"
                continue
            fi
            # Keys that may repeat (arg, env, tag and the like) are lists. Any other key
            # set twice is a mistake: only the first value would ever be used.
            if [ "$_vv_list" -eq 0 ]; then
                case $seen in
                    *$nl"$key"$nl*)
                        _vigil_val_report "$line" E_KEY_DUPLICATE "'$key' is set more than once in [$name]"
                        continue
                        ;;
                esac
                seen="$seen$key$nl"
            fi

            if [ "$_vv_type" = tagvalue ]; then
                if [ -z "$value" ]; then
                    _vv_code=E_VALUE_EMPTY
                    _vv_msg="'$key' has no value"
                elif ! [[ $value =~ $_vigil_val_re_tagvalue ]]; then
                    _vv_code=E_TAG_SYNTAX
                    _vv_msg="tag values cannot contain spaces: '$key'"
                else
                    _vv_code=''
                fi
            else
                _vigil_val_check "$_vv_type" "$key" "$value"
            fi
            if [ -n "$_vv_code" ]; then
                _vigil_val_report "$line" "$_vv_code" "$_vv_msg"
                continue
            fi

            case $_vv_type in
                tagpair)
                    case $tag_keys in
                        *$nl"${value%%=*}"$nl*)
                            _vigil_val_report "$line" E_TAG_DUPLICATE "tag '${value%%=*}' is set more than once in [$name]"
                            continue
                            ;;
                    esac
                    tag_keys="$tag_keys${value%%=*}$nl"
                    ;;
                envpair | secretpair)
                    case $env_names in
                        *$nl"${value%%=*}"$nl*)
                            _vigil_val_report "$line" E_ENV_DUPLICATE "env '${value%%=*}' is set more than once in [$name]"
                            continue
                            ;;
                    esac
                    env_names="$env_names${value%%=*}$nl"
                    ;;
                backend_refs)
                    if [ -n "$_vv_warn" ]; then
                        _vigil_val_add WARN '' "$line" W_BACKEND_DISABLED "backend '$_vv_warn' is disabled"
                    fi
                    ;;
            esac
        done

        case $kind in
            job)
                case $sub in
                    # Vigil's own workers use these ids: vigil_sender, vigil_fetch, vigil_logs, vigil_update.
                    vigil_*)
                        _vigil_val_report "$sline" E_JOB_ID_RESERVED "job ids starting with vigil_ are reserved"
                        ;;
                esac
                if [ "$has_file" -eq 0 ]; then
                    _vigil_val_report "$sline" E_KEY_REQUIRED "[$name] needs 'file'"
                fi
                if [ "$has_cron" -eq 1 ] && [ $((has_every + has_at)) -gt 0 ]; then
                    _vigil_val_report "$sline" E_SCHEDULE_BOTH "use cron, run_every or run_at, not two of them"
                elif [ "$has_cron" -eq 1 ] && [ "$has_days" -eq 1 ]; then
                    _vigil_val_report "$sline" E_SCHEDULE_BOTH "cron takes its days in its fifth field, not in run_on_days"
                elif [ "$has_cron" -eq 1 ]; then
                    # Both day fields restricted: cron runs when either matches (7.10).
                    if vigil_cron_parse "$cron_value" && [ "$_vc_domstar" = 0 ] && [ "$_vc_dowstar" = 0 ]; then
                        _vigil_val_add WARN '' "$cron_line" W_CRON_DAYS "'cron' sets both the day of the month and the day of the week: it runs on either, not only when both match"
                    fi
                elif [ "$has_every" -eq 1 ] && [ "$has_at" -eq 1 ]; then
                    _vigil_val_report "$sline" E_SCHEDULE_BOTH "use run_every or run_at, not both; list the times in run_at"
                elif [ "$has_every" -eq 0 ] && [ "$has_at" -eq 0 ]; then
                    if [ "$has_days" -eq 1 ]; then
                        _vigil_val_report "$sline" E_SCHEDULE_DAYS_ONLY "run_on_days needs run_every or run_at"
                    else
                        _vigil_val_report "$sline" E_SCHEDULE_NONE "[$name] needs run_every, run_at or cron"
                    fi
                fi
                # Scripts from versionless sources are pinned by digest (6.9).
                if [ "$has_sha256" -eq 0 ]; then
                    case $_vv_jtype in
                        https | sftp)
                            _vigil_val_report "$sline" E_SHA256_REQUIRED "[$name] needs 'sha256': scripts from $_vv_jtype sources are pinned by digest"
                            ;;
                        local)
                            _vigil_val_add WARN '' "$sline" W_SCRIPT_UNPINNED "[$name] has no 'sha256'; its script follows changes in the source, so hosts may briefly differ"
                            ;;
                    esac
                fi
                ;;
            source)
                req=''
                if [ "$has_type" -eq 0 ]; then
                    req=type
                else
                    case $_vv_stype in
                        local) req='path' ;;
                        git) req='url ref' ;;
                        https) req='url' ;;
                        sftp) req='host path' ;;
                    esac
                    for key in $req; do
                        case $seen in
                            *$nl"$key"$nl*) ;;
                            *) req=$key; break ;;
                        esac
                        req=''
                    done
                fi
                if [ -n "$req" ]; then
                    _vigil_val_report "$sline" E_KEY_REQUIRED "[$name] needs '$req'"
                fi
                ;;
            secret_store)
                # Required keys (6.5.3).
                req=type
                case $_vv_sstype in
                    helper) req='type command' ;;
                    azure_keyvault) req='type vault auth' ;;
                    hashicorp_vault) req='type url auth' ;;
                    aws_secrets_manager) req='type region auth' ;;
                    gcp_secret_manager) req='type project auth' ;;
                esac
                for key in $req; do
                    case $seen in
                        *$nl"$key"$nl*) ;;
                        *) _vigil_val_report "$sline" E_KEY_REQUIRED "[$name] needs '$key'"; req=''; break ;;
                    esac
                done
                # And the keys its authentication method needs.
                if [ -n "$req" ]; then
                    _vigil_val_first "$si" auth
                    case $_vv_sstype:$_vv_first in
                        azure_keyvault:service_principal) req='tenant_id client_id client_secret' ;;
                        hashicorp_vault:token) req='token' ;;
                        hashicorp_vault:approle) req='role_id secret_id' ;;
                        aws_secrets_manager:access_keys) req='access_key_id secret_access_key' ;;
                        gcp_secret_manager:service_account_key) req='service_account_key' ;;
                        *) req='' ;;
                    esac
                    for key in $req; do
                        case $seen in
                            *$nl"$key"$nl*) ;;
                            *) _vigil_val_report "$sline" E_KEY_REQUIRED "[$name] needs '$key' for auth = $_vv_first"; break ;;
                        esac
                    done
                    # The vendor CLI only signs in where it keeps no
                    # credential on disk (6.5.3).
                    auth=$_vv_first
                    _vigil_val_first "$si" client
                    if [ "$_vv_first" = cli ]; then
                        case $_vv_sstype:$auth in
                            azure_keyvault:service_principal)
                                _vigil_val_report "$sline" E_STORE_CLIENT "[$name] client = cli cannot use auth = $auth: az login would keep the client secret on disk"
                                ;;
                            gcp_secret_manager:service_account_key)
                                _vigil_val_report "$sline" E_STORE_CLIENT "[$name] client = cli cannot use auth = $auth: gcloud reads a key only from a file"
                                ;;
                        esac
                    fi
                fi
                ;;
            log_forward | log_destination)
                # Required keys (13.4.1).
                req='destination'
                if [ "$kind" = log_destination ]; then
                    # By the first type, as for every key set twice.
                    _vigil_val_first "$si" type
                    case $_vv_first in
                        splunk) req='type endpoint token' ;;
                        datadog) req='type endpoint api_key' ;;
                        *) req='type endpoint' ;;
                    esac
                fi
                for key in $req; do
                    case $seen in
                        *$nl"$key"$nl*) ;;
                        *) _vigil_val_report "$sline" E_KEY_REQUIRED "[$name] needs '$key'"; break ;;
                    esac
                done
                ;;
            vigil)
                # config_source and config_file go together.
                if [ -n "$pointer" ] && [ "$has_config_file" -eq 0 ]; then
                    _vigil_val_report "$sline" E_KEY_REQUIRED "[$name] needs 'config_file' with 'config_source'"
                elif [ -z "$pointer" ] && [ "$has_config_file" -eq 1 ]; then
                    _vigil_val_report "$sline" E_KEY_REQUIRED "[$name] needs 'config_source' with 'config_file'"
                fi
                # One place for releases (18.7): which one to use is not guessed.
                if [ "$has_release_url" -eq 1 ] && [ "$has_release_path" -eq 1 ]; then
                    _vigil_val_report "$sline" E_RELEASE_BOTH "[$name] sets both 'release_url' and 'release_path': use one"
                fi
                # A login for a release_url (18.7): the pair, and only for one.
                if [ -z "$pointer" ] && [ $((has_release_hname + has_release_hvalue)) -eq 1 ]; then
                    _vigil_val_report "$sline" E_RELEASE_HEADER "[$name] needs both 'release_header_name' and 'release_header_value'"
                elif [ -z "$pointer" ] && [ "$has_release_hname" -eq 1 ] && [ "$has_release_url" -eq 0 ]; then
                    _vigil_val_report "$sline" E_RELEASE_HEADER "[$name] sets 'release_header_name' without 'release_url': the header is sent only to a release_url"
                fi
                ;;
            runner)
                if [ "$has_command" -eq 0 ]; then
                    _vigil_val_report "$sline" E_KEY_REQUIRED "[$name] needs 'command'"
                fi
                ;;
            backend)
                if [ "$has_type" -eq 0 ]; then
                    case $VIGIL_BACKEND_TYPES in
                        *$nl"$sub"$nl*) ;;
                        *) _vigil_val_report "$sline" E_BACKEND_TYPE "[$name] needs 'type': '$sub' is not a backend type" ;;
                    esac
                fi
                # A webhook needs somewhere to post (15.3).
                if [ "$btype" = webhook ] && [ "$has_endpoint" -eq 0 ]; then
                    _vigil_val_report "$sline" E_KEY_REQUIRED "[$name] needs 'endpoint'"
                fi
                ;;
        esac
    done

    _vigil_val_collisions

    local i=0
    while [ "$i" -lt "${#VIGIL_VAL_KIND[@]}" ]; do
        # Only ERROR rejects the file. INVALID sets one job aside and WARN is advice.
        if [ "${VIGIL_VAL_KIND[$i]}" = ERROR ]; then
            return 1
        fi
        i=$((i + 1))
    done
    return 0
}

# Warns when two jobs' different base metric names become the same name in
# a backend that only allows underscores (spec 14.1): "a.b_c" and "a_b.c"
# are both a_b_c there. Only jobs sending to the same such backend clash.
_vigil_val_collisions() {
    local nl=$'\n' s name type under list item i j
    local us=$nl
    local -a jname jbase junder jline jset
    jname=() jbase=() junder=() jline=() jset=()

    # Enabled backends whose format allows only underscores in names.
    s=0
    while [ "$s" -lt "${#VIGIL_CFG_SEC_NAME[@]}" ]; do
        name=${VIGIL_CFG_SEC_NAME[$s]}
        case $name in
            backend.*)
                _vigil_val_first "$s" type
                type=${_vv_first:-${name#backend.}}
                case $_vv_disabled in
                    *$nl"${name#backend.}"$nl*) ;;
                    *)
                        case $type in
                            file | prometheus | victoriametrics) us="$us${name#backend.}$nl" ;;
                        esac
                        ;;
                esac
                ;;
        esac
        s=$((s + 1))
    done
    [ "$us" = "$nl" ] && return 0

    # The default backend list, as for a job without "backends".
    local deflist=''
    vigil_config_section defaults
    if [ "$VIGIL_CFG_SEC" -ge 0 ]; then
        _vigil_val_first "$VIGIL_CFG_SEC" backends
        deflist=$_vv_first
    fi

    s=0
    while [ "$s" -lt "${#VIGIL_CFG_SEC_NAME[@]}" ]; do
        name=${VIGIL_CFG_SEC_NAME[$s]}
        case $name in
            job.*) ;;
            *) s=$((s + 1)); continue ;;
        esac
        _vigil_val_first "$s" metric_name
        item=${_vv_first:-${name#job.}}
        if ! [[ $item =~ $_vigil_val_re_metric ]]; then
            s=$((s + 1))
            continue
        fi
        _vigil_val_first "$s" backends
        list=${_vv_first:-$deflist}
        # The underscore-only backends this job sends to.
        local set=$nl
        if [ -n "$list" ]; then
            _vigil_val_split "$list"
            for type in "${_vv_items[@]}"; do
                case $us in *$nl"$type"$nl*) set="$set$type$nl" ;; esac
            done
        else
            set=$us
        fi
        if [ "$set" != "$nl" ]; then
            i=${#jname[@]}
            jname[$i]=${name#job.}
            jbase[$i]=$item
            junder[$i]=${item//./_}
            jline[$i]=${VIGIL_CFG_SEC_LINE[$s]}
            jset[$i]=$set
        fi
        s=$((s + 1))
    done

    j=1
    while [ "$j" -lt "${#jname[@]}" ]; do
        i=0
        while [ "$i" -lt "$j" ]; do
            if [ "${junder[$i]}" = "${junder[$j]}" ] && [ "${jbase[$i]}" != "${jbase[$j]}" ]; then
                under=''
                for type in ${jset[$j]}; do
                    case ${jset[$i]} in *$nl"$type"$nl*) under=$type; break ;; esac
                done
                if [ -n "$under" ]; then
                    _vigil_val_add WARN '' "${jline[$j]}" W_METRIC_COLLISION "metric '${jbase[$j]}' becomes '${junder[$j]}' in backend '$under', the same as '${jbase[$i]}' of [job.${jname[$i]}]"
                    break
                fi
            fi
            i=$((i + 1))
        done
        j=$((j + 1))
    done
}

# vigil_config_validate_dump
# Prints the last parse's errors and validation records in the conformance
# format, one per line:
#   ERROR TAB <line> TAB <code>                 parser errors, then validation
#   INVALID TAB <job> TAB <line> TAB <code>
#   WARN TAB <line> TAB <code>
vigil_config_validate_dump() {
    local i=0 e
    while [ "$i" -lt "${#VIGIL_CFG_ERRORS[@]}" ]; do
        e=${VIGIL_CFG_ERRORS[$i]}
        printf 'ERROR\t%s\t%s\n' "${e%%	*}" "$(printf '%s' "$e" | cut -f2)"
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "${#VIGIL_VAL_KIND[@]}" ]; do
        if [ "${VIGIL_VAL_KIND[$i]}" = INVALID ]; then
            printf 'INVALID\t%s\t%s\t%s\n' "${VIGIL_VAL_JOB[$i]}" "${VIGIL_VAL_LINE[$i]}" "${VIGIL_VAL_CODE[$i]}"
        else
            printf '%s\t%s\t%s\n' "${VIGIL_VAL_KIND[$i]}" "${VIGIL_VAL_LINE[$i]}" "${VIGIL_VAL_CODE[$i]}"
        fi
        i=$((i + 1))
    done
}
