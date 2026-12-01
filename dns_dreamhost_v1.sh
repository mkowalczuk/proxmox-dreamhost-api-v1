#!/usr/bin/env sh
# dns_dreamhost_v1.sh — acme.sh DNS API plugin for DreamHost REST API v1
#
# API reference: https://api.dreamhost.com (Bearer token auth)
# Endpoints used:
#   GET    https://api.dreamhost.com/v1/dns/{domain}?name=...&type=TXT
#   POST   https://api.dreamhost.com/v1/dns/{domain}
#   DELETE https://api.dreamhost.com/v1/dns/{domain}
#   GET    https://api.dreamhost.com/v1/tasks/{taskId}
#
# Required token scopes: dns:read, dns:write
#
# Usage: set DH_API_V1_TOKEN in acme.sh account config, or export before calling.
#
# shellcheck shell=sh

DH_API_V1_BASE="https://api.dreamhost.com"
DH_API_V1_MAX_POLL=30   # maximum poll attempts for async task (~60 s at 2 s each)
DH_API_V1_POLL_SLEEP=2  # seconds between task polls

########################################
# Public entry points
########################################

# dns_dreamhost_v1_add fulldomain txtvalue
#   Creates a TXT record for the ACME challenge.
dns_dreamhost_v1_add() {
  fulldomain="$1"
  txtvalue="$2"

  _dh_v1_load_token || return 1

  _info "DreamHost v1: Adding TXT record for ${fulldomain}"

  _dh_v1_find_zone "${fulldomain}" || return 1
  # _dh_zone and _dh_relname are set by _dh_v1_find_zone

  _dh_v1_create_txt "${_dh_zone}" "${_dh_relname}" "${txtvalue}" || return 1
}

# dns_dreamhost_v1_rm fulldomain txtvalue
#   Removes a TXT record after the ACME challenge completes.
dns_dreamhost_v1_rm() {
  fulldomain="$1"
  txtvalue="$2"

  _dh_v1_load_token || return 1

  _info "DreamHost v1: Removing TXT record for ${fulldomain}"

  _dh_v1_find_zone "${fulldomain}" || return 1

  _dh_v1_delete_txt "${_dh_zone}" "${_dh_relname}" "${txtvalue}" || return 1
}

########################################
# Internal helpers
########################################

# Load and persist DH_API_V1_TOKEN via acme.sh account conf helpers.
_dh_v1_load_token() {
  DH_API_V1_TOKEN="${DH_API_V1_TOKEN:-}"

  _readaccountconf_mutable DH_API_V1_TOKEN
  if [ -z "${DH_API_V1_TOKEN}" ]; then
    _err "DreamHost v1: DH_API_V1_TOKEN is not set."
    _err "Export DH_API_V1_TOKEN=<your bearer token> before calling acme.sh,"
    _err "or set it in the acme.sh account configuration."
    return 1
  fi
  _saveaccountconf_mutable DH_API_V1_TOKEN "${DH_API_V1_TOKEN}"
}

# _dh_v1_find_zone fulldomain
#   Iteratively strips leading labels until the DreamHost API returns 200 for
#   GET /v1/dns/{candidate}.  Sets _dh_zone (apex) and _dh_relname (relative
#   record name, "@" for the apex itself).
_dh_v1_find_zone() {
  _fqdn="$1"
  # Strip a trailing dot if present.
  _fqdn="${_fqdn%.}"

  _candidate="${_fqdn}"
  while true; do
    _dh_v1_get_records "${_candidate}" "_dh_v1_find_zone_probe" && {
      _dh_zone="${_candidate}"
      # Compute relative name: strip ".<zone>" suffix from the full domain.
      if [ "${_fqdn}" = "${_candidate}" ]; then
        _dh_relname="@"
      else
        _dh_relname="${_fqdn%."${_candidate}"}"
      fi
      _debug "DreamHost v1: zone=${_dh_zone} relname=${_dh_relname}"
      return 0
    }

    # Strip the leftmost label and try the parent.
    _parent="${_candidate#*.}"
    if [ "${_parent}" = "${_candidate}" ] || [ -z "${_parent}" ]; then
      _err "DreamHost v1: Could not find a hosted zone for '${_fqdn}'."
      return 1
    fi
    _candidate="${_parent}"
  done
}

# Probe helper: succeed only when the HTTP response body is valid JSON with a
# "data" key (200 OK from the DreamHost DNS list endpoint).
_dh_v1_find_zone_probe() {
  # _dh_v1_get_records sets _dh_response; we just need to know it was 200.
  # The calling convention passes the raw response via _dh_response.
  _contains "${_dh_response}" '"data"'
}

# _dh_v1_get_records zone [name_filter]
#   GETs /v1/dns/{zone}?name={name_filter}&type=TXT and stores the raw JSON
#   body in _dh_response.  Returns 0 on HTTP 200, 1 otherwise.
_dh_v1_get_records() {
  _zone="$1"
  _name_filter="${2:-}"

  _url="${DH_API_V1_BASE}/v1/dns/${_zone}"
  if [ -n "${_name_filter}" ]; then
    _url="${_url}?name=${_name_filter}&type=TXT"
  fi

  _dh_v1_set_headers
  _dh_response="$(_get "${_url}")"
  _ret=$?

  _debug2 "_dh_v1_get_records response: ${_dh_response}"

  if [ "${_ret}" -ne 0 ]; then
    return 1
  fi
  # A 404 from DreamHost contains "domain_not_found"; treat that as failure.
  if _contains "${_dh_response}" '"domain_not_found"'; then
    return 1
  fi
  if ! _contains "${_dh_response}" '"data"'; then
    return 1
  fi
  return 0
}

# _dh_v1_create_txt zone relname txtvalue
#   POSTs a new TXT record and polls the returned task until success/failure.
_dh_v1_create_txt() {
  _zone="$1"
  _relname="$2"
  _content="$3"

  _url="${DH_API_V1_BASE}/v1/dns/${_zone}"
  _body="{\"records\":[{\"name\":\"${_relname}\",\"type\":\"TXT\",\"fields\":{\"content\":\"${_content}\"}}]}"

  _dh_v1_set_headers
  _dh_response="$(_post "${_body}" "${_url}" "" "POST")"
  _debug2 "_dh_v1_create_txt response: ${_dh_response}"

  _dh_v1_wait_for_task "${_dh_response}" "create TXT" || return 1
}

# _dh_v1_delete_txt zone relname txtvalue
#   Looks up the exact canonical value via GET, then sends a DELETE request and
#   polls the task.
_dh_v1_delete_txt() {
  _zone="$1"
  _relname="$2"
  _content="$3"

  # Fetch existing records to obtain the canonical "value" field required by
  # the DreamHost DELETE endpoint.
  if ! _dh_v1_get_records "${_zone}" "${_relname}"; then
    _err "DreamHost v1: Failed to list records for zone '${_zone}'."
    return 1
  fi

  # Extract the canonical value for the matching TXT record.
  # The API returns: {"data":[{"name":"...","value":"...","type":"TXT",...}]}
  # We pick the first TXT record whose value contains our txtvalue.
  _canonical_value="$(_dh_v1_extract_txt_value "${_dh_response}" "${_content}")"
  if [ -z "${_canonical_value}" ]; then
    _err "DreamHost v1: TXT record '${_relname}' with value '${_content}' not found in zone '${_zone}'."
    return 1
  fi

  _url="${DH_API_V1_BASE}/v1/dns/${_zone}"
  # Escape double quotes in the canonical value for JSON safety.
  _safe_val="$(printf '%s' "${_canonical_value}" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  _safe_relname="$(printf '%s' "${_relname}" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  _body="{\"record\":{\"name\":\"${_safe_relname}\",\"type\":\"TXT\",\"value\":\"${_safe_val}\"}}"

  _dh_v1_set_headers
  _dh_response="$(_post "${_body}" "${_url}" "" "DELETE")"
  _debug2 "_dh_v1_delete_txt response: ${_dh_response}"

  _dh_v1_wait_for_task "${_dh_response}" "delete TXT" || return 1
}

# _dh_v1_extract_txt_value json_body txtcontent
#   Extracts the "value" field from the first TXT record in the JSON response
#   whose "value" field equals txtcontent.  Uses sed/awk — no jq required.
_dh_v1_extract_txt_value() {
  _json="$1"
  _want="$2"

  # Normalise: collapse the entire JSON onto one line, then split on record
  # boundaries.  Each record is wrapped in {...} inside the "data" array.
  # We use awk to find the record block that contains the target value.
  printf '%s' "${_json}" | tr -d '\n\r' | \
    sed 's/},{/}\n{/g' | \
    awk -v want="${_want}" '
      /\"type\":\"TXT\"/ && index($0, "\"" want "\"") {
        # Extract the "value" field from this record line.
        match($0, /"value":"[^"]*"/)
        if (RSTART > 0) {
          seg = substr($0, RSTART, RLENGTH)
          gsub(/^"value":"/, "", seg)
          gsub(/"$/, "", seg)
          print seg
          exit
        }
      }
    '
}

# _dh_v1_wait_for_task json_response action_label
#   Parses the taskId from an async 202 response and polls until the task
#   reaches a terminal state.  Returns 0 on success, 1 on failure/timeout.
_dh_v1_wait_for_task() {
  _resp="$1"
  _action="$2"

  # Extract taskId — it's a decimal string in the JSON.
  _task_id="$(printf '%s' "${_resp}" | _egrep_o '"taskId":"[0-9]+"' | _egrep_o '[0-9]+')"
  if [ -z "${_task_id}" ]; then
    # If the response doesn't contain a taskId the request may have been
    # synchronous or failed outright.
    if _contains "${_resp}" '"code"'; then
      _err "DreamHost v1: ${_action} request failed: ${_resp}"
      return 1
    fi
    # No error code and no taskId — treat as success (unexpected but safe).
    _debug "DreamHost v1: ${_action}: no taskId in response, assuming success."
    return 0
  fi

  _debug "DreamHost v1: ${_action}: polling task ${_task_id}"

  _poll=0
  while [ "${_poll}" -lt "${DH_API_V1_MAX_POLL}" ]; do
    _sleep "${DH_API_V1_POLL_SLEEP}"

    _dh_v1_set_headers
    _task_resp="$(_get "${DH_API_V1_BASE}/v1/tasks/${_task_id}")"
    _debug2 "_dh_v1_wait_for_task poll response: ${_task_resp}"

    _status="$(printf '%s' "${_task_resp}" | _egrep_o '"status":"[^"]*"' | _egrep_o ':[^}]*' | tr -d ':"')"
    _debug "DreamHost v1: task ${_task_id} status=${_status}"

    case "${_status}" in
      success)
        _info "DreamHost v1: ${_action} completed successfully."
        return 0
        ;;
      failure|died|killed|canceled)
        _err "DreamHost v1: ${_action} task ${_task_id} ended with status '${_status}'."
        return 1
        ;;
      scheduled|*)
        # Still pending; keep polling.
        ;;
    esac

    _poll=$((_poll + 1))
  done

  _err "DreamHost v1: ${_action} task ${_task_id} did not complete within $(( DH_API_V1_MAX_POLL * DH_API_V1_POLL_SLEEP )) seconds."
  return 1
}

# Set HTTP headers used by acme.sh's _get/_post helpers.
_dh_v1_set_headers() {
  export _H1="Authorization: Bearer ${DH_API_V1_TOKEN}"
  export _H2="Content-Type: application/json"
  export _H3="Accept: application/json"
}
