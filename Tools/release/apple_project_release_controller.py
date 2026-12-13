"""Entrypoint in the independently installed project controller zipapp."""

import os
import re
import sys
import time
from dataclasses import dataclass

from project_push_controller_review import CONTROLLER_BRANCH, CONTROLLER_PATH, REPOSITORY_ID, require
from protected_apple_release_adapters import run_authenticated_development_handoff


@dataclass(frozen=True)
class Dispatch:
    controller: str
    run: str
    attempt: str
    candidate: str
    packaging_run: str
    packaging_attempt: str


def dispatch(env):
    revision = env.get("GITHUB_SHA")
    source = env.get("CANDIDATE_SHA")
    require(env.get("GITHUB_REPOSITORY_ID") == str(REPOSITORY_ID)
            and env.get("GITHUB_REPOSITORY") == "djconnect-music-dj/djconnect-app"
            and env.get("GITHUB_REF") == "refs/heads/" + CONTROLLER_BRANCH
            and env.get("GITHUB_REF_PROTECTED") == "true"
            and env.get("GITHUB_EVENT_NAME") == "workflow_dispatch"
            and env.get("GITHUB_WORKFLOW_REF") ==
            "djconnect-music-dj/djconnect-app/" + CONTROLLER_PATH + "@refs/heads/" + CONTROLLER_BRANCH
            and env.get("GITHUB_WORKFLOW_SHA") == revision == env.get("APPROVED_CONTROLLER_SHA")
            and all(isinstance(s, str) and re.fullmatch(r"[a-f0-9]{40}", s) for s in (source, revision))
            and source != revision)
    numbers = [env.get(key) for key in ("GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT", "PACKAGE_RUN", "PACKAGE_ATTEMPT")]
    require(all(isinstance(n, str) and re.fullmatch(r"[1-9][0-9]{0,18}", n) for n in numbers)
            and numbers[0] != numbers[2])
    return Dispatch(revision, numbers[0], numbers[1], source, numbers[2], numbers[3])


def execute(request, custody, *, clock=time.time_ns):
    # The installed port authenticates GitHub, the collector seal, asset and
    # exclusive running job independently. Dispatch inputs only locate them.
    with custody.open_exact_attempt(request) as authority:
        job, pin = authority.job, authority.pin
        require(job.run.head_sha == pin.controller_revision == request.controller
                and (job.run.run, job.run.attempt) == (request.run, request.attempt)
                and authority.qualification.head_sha == request.candidate
                and (authority.packaging.run, authority.packaging.attempt) ==
                (request.packaging_run, request.packaging_attempt))
        return run_authenticated_development_handoff(
            ipad_review=getattr(authority, "ipad_review", None),
            pin=pin, job=job, collector_policy=authority.collector_policy, signer_policy=authority.signer_policy,
            seal=authority.seal, signature=authority.signature, qualification=authority.qualification,
            packaging=authority.packaging, asset=authority.asset, source=request.candidate,
            private_unsigned_path=authority.private_unsigned_path, now_ms=clock() // 1_000_000,
            expires_at_ms=authority.expires_at_ms, exclusive_job_is_current=authority.exclusive_job_is_current,
            upload_exact_member=authority.upload_exact_member, read_by_id=authority.read_by_id)


def main():
    try:
        request = dispatch(os.environ)
        # This deployment-owned module lives inside the independently pinned
        # zipapp. The repository deliberately supplies no default authority.
        import apple_project_controller_custody as custody
        execute(request, custody)
    except Exception:
        sys.exit("Protected Apple signing controller unavailable")
    print("Both redacted release artifacts verified")


if __name__ == "__main__":
    main()
