import os
import requests
from requests.auth import HTTPBasicAuth


JENKINS_URL = os.environ["JENKINS_URL"].rstrip("/")
JENKINS_USER = os.environ["JENKINS_USER"]
JENKINS_TOKEN = os.environ["JENKINS_TOKEN"]


def get_jenkins_logs(build_url: str) -> str:
    """Retrieve console logs from a Jenkins build."""

    # Allow access only to our Jenkins server
    if not build_url.startswith(JENKINS_URL + "/job/"):
        raise ValueError("Invalid Jenkins build URL")

    url = build_url.rstrip("/") + "/consoleText"

    response = requests.get(
        url,
        auth=HTTPBasicAuth(JENKINS_USER, JENKINS_TOKEN),
        timeout=30,
    )

    response.raise_for_status()

    return response.text
