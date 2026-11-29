from jenkins_tools import get_jenkins_logs


build_url = input("Jenkins Build URL: ").strip()

logs = get_jenkins_logs(build_url)

print("\n--- Jenkins Build Logs ---\n")
print(logs[-5000:])
