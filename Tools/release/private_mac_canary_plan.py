"""Source-only private Mac canary run checks; no signing, publication or mount."""

import hashlib
import re

REPOSITORY = "djconnect-music-dj/djconnect-app"
REPOSITORY_ID = "1264041589"
WORKFLOW_REF = f"{REPOSITORY}/.github/workflows/apple-secure-distribution-relay.yml@refs/heads/main"
ENVIRONMENT = "apple-secure-distribution"
ROLE = "dev.djconnect.mac.runtime-broker"
PROFILE = "macos_sandbox_apns_production_app_attest_v1"
SCOPE = "macmini-ha-dev-v1"
MARKER = "DJConnectProtectedMacCanary"


def require(claim):
    if not claim:
        raise ValueError("Protected Mac canary plan is not admissible")


def matches(value, pattern):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def hex_string(value, length):
    return matches(value, f"[a-f0-9]{{{length}}}")


def decimal(value):
    return matches(value, r"[1-9][0-9]{0,15}")


def sealed_pin_plan(protected_instance, measured_broker):
    """Project static metadata *before* host catalog signing.

    Inputs are compared only. They must come from the already authoritative
    selected-target manifest and protected signature measurement, not from an
    app claim. The output is a plan and never writes a signed app or profile.
    """
    require(set(protected_instance) == {"target_device", "ha_environment", "ha_install_id"})
    require(protected_instance["target_device"] == "macmini" and protected_instance["ha_environment"] == "ha-dev")
    install_id = protected_instance["ha_install_id"]
    require(matches(install_id, r"[A-Za-z0-9_-]{1,128}"))
    require(set(measured_broker) == {"role", "team_id", "architecture", "distribution", "group",
                                    "leaf_sha1", "cdhash", "signed_executable_sha256"})
    require(measured_broker["role"] == ROLE and measured_broker["team_id"] == "ZEML4LPXH4"
            and measured_broker["architecture"] == "arm64" and measured_broker["distribution"] == "development"
            and measured_broker["group"] == "group.dev.djconnect"
            and hex_string(measured_broker["leaf_sha1"], 40) and hex_string(measured_broker["cdhash"], 40)
            and hex_string(measured_broker["signed_executable_sha256"], 64))
    return {MARKER: {
        "version": 1, "scope": SCOPE, "installationSHA256": hashlib.sha256(install_id.encode("ascii")).hexdigest(),
        "brokerCertificateSHA1": measured_broker["leaf_sha1"], "brokerCDHash": measured_broker["cdhash"],
    }}


def live_scope_plan(sealed, approval, catalog_fact, runtime_job_fact, now_ms):
    """Check prepared authorization inputs from a later protected run.

    Facts must come from the trusted catalog/runner/approval services. This
    pure comparator neither acquires those permissions nor issues a mount.
    """
    pin = sealed[MARKER]
    require(set(sealed) == {MARKER} and set(pin) == {"version", "scope", "installationSHA256", "brokerCertificateSHA1",
                                                         "brokerCDHash"}
            and type(pin["version"]) is int and pin["version"] == 1 and pin["scope"] == SCOPE
            and hex_string(pin["installationSHA256"], 64) and hex_string(pin["brokerCertificateSHA1"], 40)
            and hex_string(pin["brokerCDHash"], 40))
    require(approval["mode"] == "macmini-ha-dev-protected-canary-v1"
            and approval["target_device"] == "macmini" and approval["ha_environment"] == "ha-dev"
            and approval["architecture"] == "arm64" and approval["apns_environment"] == "sandbox"
            and approval["attestation_profile"] == PROFILE)
    require(matches(approval["ha_install_id"], r"[A-Za-z0-9_-]{1,128}"))
    require(hashlib.sha256(approval["ha_install_id"].encode("ascii")).hexdigest() == pin["installationSHA256"])
    require(runtime_job_fact["workflow_ref"] == WORKFLOW_REF and runtime_job_fact["environment"] == ENVIRONMENT
            and runtime_job_fact["repository_id"] == REPOSITORY_ID and runtime_job_fact["ref"] == "refs/heads/main"
            and runtime_job_fact["runner_environment"] == "self-hosted" and runtime_job_fact["event_name"] == "workflow_dispatch"
            and hex_string(runtime_job_fact["approved_host_binding"], 64))
    pinned_run = approval["broker_scope"]
    require(all(pinned_run[k] == runtime_job_fact[k] for k in (
        "workflow_ref", "workflow_sha", "environment", "repository_id", "ref", "run_id", "run_attempt",
        "runner_environment", "event_name", "check_run_id", "approved_host_binding")))
    require(hex_string(runtime_job_fact["workflow_sha"], 40) and all(decimal(runtime_job_fact[k]) for k in ("run_id", "run_attempt", "check_run_id")))
    require(catalog_fact["repository"] == REPOSITORY and catalog_fact["conclusion"] == "success"
            and catalog_fact["run_id"] == approval["catalog_run_id"] and catalog_fact["run_attempt"] == approval["catalog_run_attempt"]
            and catalog_fact["run_id"] != runtime_job_fact["run_id"] and catalog_fact["target_device"] == "macmini")
    require(all(catalog_fact[k] == approval[k] for k in ("candidate_sha", "signed_build", "distribution_receipt_sha256",
            "core_manifest_sha256", "signed_executable_sha256", "installed_cdhash")))
    require(all(hex_string(approval[k], 64) for k in ("distribution_receipt_sha256", "core_manifest_sha256", "signed_executable_sha256",
                                                     "witness_key_thumbprint_sha256", "pair_binding", "core_key_thumbprint"))
            and hex_string(approval["installed_cdhash"], 40) and hex_string(approval["candidate_sha"], 40)
            and decimal(approval["signed_build"]))
    require(all(matches(approval[k], r"[A-Za-z0-9_-]{1,128}") for k in ("approval_id", "credential_id", "operation_id", "pairing_generation")))
    start, end = approval["starts_at_ms"], approval["expires_at_ms"]
    require(all(type(t) is int for t in (start, end, now_ms)) and 0 < start <= now_ms < end <= 9_007_199_254_740_991
            and end - start <= 600_000)
    return {**pin, "approvalID": approval["approval_id"], "operationID": approval["operation_id"],
            "runID": runtime_job_fact["run_id"], "runAttempt": runtime_job_fact["run_attempt"], "expiresAtMS": end}
