#!/usr/bin/env bash
# Static validation for the authenticated dashboard path and its Secret
# references. This does not contact a cluster and never reads a Secret value.
#
# Usage:
#   ./scripts/check-monitoring-security.sh
#
# Requires Ruby (present on macOS and GitHub-hosted Ubuntu) for YAML parsing.
# Exit status: 0 clean, 1 a policy/manifest violation, 2 missing parser.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "check-monitoring-security: not inside a git work tree" >&2
  exit 2
}
cd "$repo_root"

if ! command -v ruby >/dev/null 2>&1; then
  echo "check-monitoring-security: ruby is required for YAML parsing" >&2
  exit 2
fi

ruby - <<'RUBY'
require 'yaml'

ROOT = Dir.pwd
errors = []

def dig_value(hash, *keys)
  keys.inject(hash) do |node, key|
    node.is_a?(Hash) ? node[key] : nil
  end
end

def check(errors, condition, message)
  errors << message unless condition
end

def parse_docs(errors, relative_path)
  path = File.join(ROOT, relative_path)
  docs = YAML.load_stream(File.read(path))
  docs.compact
rescue StandardError => e
  errors << "#{relative_path}: YAML parse failed: #{e.message.lines.first.to_s.strip}"
  []
end

yaml_paths = Dir.glob(File.join(ROOT, 'deploy', '**', '*.yaml')).sort
yaml_paths += Dir.glob(File.join(ROOT, 'deploy', '**', '*.yml')).sort
yaml_paths.uniq!

parsed = {}
yaml_paths.each do |absolute|
  relative = absolute.sub("#{ROOT}/", '')
  next unless relative.start_with?(
    'deploy/monitoring/',
    'deploy/monitoring-config/',
    'deploy/miladyos-self/',
    'deploy/argocd-apps/apps/monitoring'
  )

  parsed[relative] = parse_docs(errors, relative)
end

# ---------------------------------------------------------------------------
# 1. Grafana values: no anonymous access, no plaintext admin password, and a
#    Secret reference for the admin credential.
# ---------------------------------------------------------------------------
values_path = 'deploy/monitoring/kube-prometheus-stack-values.yaml'
values_docs = parsed.fetch(values_path, [])
values = values_docs.first

if values.is_a?(Hash)
  grafana = values['grafana']
  check(errors, grafana.is_a?(Hash), "#{values_path}: missing top-level grafana values")

  if grafana.is_a?(Hash)
    check(errors, dig_value(grafana, 'grafana.ini', 'auth.anonymous', 'enabled') == false,
          "#{values_path}: Grafana anonymous access must be explicitly disabled")
    check(errors, dig_value(grafana, 'grafana.ini', 'auth', 'disable_login_form') == false,
          "#{values_path}: the Grafana login form must stay enabled")
    check(errors, dig_value(grafana, 'grafana.ini', 'auth.basic', 'enabled') == true,
          "#{values_path}: Grafana basic login must stay enabled")
    check(errors, dig_value(grafana, 'grafana.ini', 'users', 'allow_sign_up') == false,
          "#{values_path}: Grafana self-signup must stay disabled")

    check(errors, !grafana.key?('adminPassword'),
          "#{values_path}: adminPassword must not be present; use admin.existingSecret")
    check(errors, dig_value(grafana, 'admin', 'existingSecret') == 'grafana-admin',
          "#{values_path}: Grafana admin credential must reference Secret grafana-admin")
    check(errors, dig_value(grafana, 'admin', 'userKey') == 'admin-user',
          "#{values_path}: Grafana admin userKey must be admin-user")
    check(errors, dig_value(grafana, 'admin', 'passwordKey') == 'admin-password',
          "#{values_path}: Grafana admin passwordKey must be admin-password")

    env = grafana['env']
    if env.is_a?(Hash)
      check(errors, !env.key?('GF_SECURITY_ADMIN_PASSWORD'),
            "#{values_path}: GF_SECURITY_ADMIN_PASSWORD must not be set in public values")
      check(errors, !env.key?('GF_SECURITY_ADMIN_USER'),
            "#{values_path}: GF_SECURITY_ADMIN_USER must not be set in public values")
    end

    check(errors, dig_value(grafana, 'envValueFrom', 'GF_ANALYTICS_GOOGLE_ANALYTICS_4_ID',
                            'secretKeyRef', 'name') == 'grafana-ga4',
          "#{values_path}: GA4 value must come from the grafana-ga4 Secret")

    ingress = grafana['ingress']
    check(errors, ingress.is_a?(Hash) && ingress['enabled'] == true,
          "#{values_path}: Grafana ingress must be enabled")

    if ingress.is_a?(Hash)
      annotations = ingress['annotations'] || {}
      check(errors, annotations['nginx.ingress.kubernetes.io/auth-type'] == 'basic',
            "#{values_path}: Grafana ingress must require basic auth")
      check(errors, annotations['nginx.ingress.kubernetes.io/auth-secret'] == 'grafana-basic-auth',
            "#{values_path}: Grafana ingress basic auth must reference Secret grafana-basic-auth")
      check(errors, annotations['nginx.ingress.kubernetes.io/auth-secret-type'] == 'auth-file',
            "#{values_path}: Grafana basic auth must use the auth-file key")
      check(errors, annotations['nginx.ingress.kubernetes.io/enable-access-log'] == 'true',
            "#{values_path}: Grafana ingress must enable access logging")
      check(errors, annotations['nginx.ingress.kubernetes.io/force-ssl-redirect'] == 'true',
            "#{values_path}: Grafana ingress must force HTTPS")

      hosts = Array(ingress['hosts']).map { |h| h.is_a?(Hash) ? h['host'] : h }.compact
      check(errors, !hosts.empty?, "#{values_path}: Grafana ingress must declare at least one host")

      tls_entries = Array(ingress['tls'])
      check(errors, !tls_entries.empty?, "#{values_path}: Grafana ingress must declare TLS")
      tls_hosts = []

      tls_entries.each_with_index do |tls, index|
        secret = dig_value(tls, 'secretName').to_s
        check(errors, !secret.empty?, "#{values_path}: Grafana tls[#{index}] has no secretName")
        entry_hosts = Array(tls['hosts']).compact
        check(errors, !entry_hosts.empty?,
              "#{values_path}: Grafana tls[#{index}] has no hosts")
        tls_hosts.concat(entry_hosts)

        entry_hosts.each do |host|
          expected_prefix = host.tr('.', '-')
          check(errors, secret.start_with?(expected_prefix),
                "#{values_path}: Grafana tls secretName #{secret.inspect} does not match host #{host.inspect} " \
                "(expected a name starting with #{expected_prefix})")
        end
      end

      hosts.each do |host|
        check(errors, tls_hosts.include?(host),
              "#{values_path}: Grafana host #{host.inspect} is not covered by a TLS entry")
      end
    end
  end
else
  errors << "#{values_path}: could not parse the Grafana values document"
end

# ---------------------------------------------------------------------------
# 2. No plaintext Secret objects in the manifests this change owns. Ciphertext
#    SealedSecrets are allowed, but must carry encrypted data and a target name.
# ---------------------------------------------------------------------------
%w[deploy/monitoring deploy/monitoring-config deploy/miladyos-self].each do |dir|
  Dir.glob(File.join(ROOT, dir, '**', '*.{yaml,yml}')).sort.each do |absolute|
    relative = absolute.sub("#{ROOT}/", '')
    parsed.fetch(relative, []).each do |doc|
      next unless doc.is_a?(Hash)

      case doc['kind']
      when 'Secret'
        data = doc['data'] || {}
        string_data = doc['stringData'] || {}
        check(errors, data.empty? && string_data.empty?,
              "#{relative}: plaintext Secret #{doc.dig('metadata', 'name').inspect} carries data; " \
              'use a SealedSecret or an operator-owned external reference')
      when 'SealedSecret'
        encrypted = dig_value(doc, 'spec', 'encryptedData')
        check(errors, encrypted.is_a?(Hash) && !encrypted.empty?,
              "#{relative}: SealedSecret #{doc.dig('metadata', 'name').inspect} has no encryptedData")
        check(errors, !dig_value(doc, 'spec', 'template', 'metadata', 'name').to_s.empty?,
              "#{relative}: SealedSecret #{doc.dig('metadata', 'name').inspect} has no template name")
      end
    end
  end
end

# ---------------------------------------------------------------------------
# 3. monitoring-config kustomization must resolve every referenced resource
#    and must include every SealedSecret in the directory.
# ---------------------------------------------------------------------------
kustomization_path = 'deploy/monitoring-config/kustomization.yaml'
kustomization = parsed.fetch(kustomization_path, []).first
if kustomization.is_a?(Hash)
  resources = Array(kustomization['resources'])
  resources.each do |resource|
    next if resource.include?('://')

    check(errors, File.exist?(File.join(ROOT, 'deploy/monitoring-config', resource)),
          "#{kustomization_path}: resource #{resource.inspect} does not exist")
  end

  Dir.glob(File.join(ROOT, 'deploy/monitoring-config', '*sealed*.yaml')).sort.each do |absolute|
    name = File.basename(absolute)
    check(errors, resources.include?(name),
          "#{kustomization_path}: SealedSecret #{name.inspect} is not listed in resources")
  end
else
  errors << "#{kustomization_path}: could not parse the kustomization document"
end

# ---------------------------------------------------------------------------
# 4. MiladyOS dashboard: credentials from Secret, not literal env values; the
#    dashboard ingress logs access and uses a certificate name for its host.
# ---------------------------------------------------------------------------
dashboard_path = 'deploy/miladyos-self/miladyos-bluegreen.yaml'
dashboard_docs = parsed.fetch(dashboard_path, [])
containers = dashboard_docs.map do |doc|
  next unless doc.is_a?(Hash) && doc['kind'] == 'BlueGreenDeployment'

  dig_value(doc, 'spec', 'template', 'spec', 'containers')
end.compact.flatten

miladyos_container = containers.find { |container| container['name'] == 'miladyos' }
check(errors, !miladyos_container.nil?,
      "#{dashboard_path}: could not find the miladyos container")

if miladyos_container
  env = Array(miladyos_container['env'])
  {
    'MILADY_ADMIN_ID' => 'username',
    'MILADY_ADMIN_PASSWORD' => 'password'
  }.each do |env_name, secret_key|
    entry = env.find { |item| item['name'] == env_name }
    check(errors, !entry.nil?, "#{dashboard_path}: missing #{env_name} env entry")
    next unless entry

    check(errors, !entry.key?('value'),
          "#{dashboard_path}: #{env_name} must not have a literal value")
    ref = dig_value(entry, 'valueFrom', 'secretKeyRef')
    check(errors, ref.is_a?(Hash) && ref['name'] == 'miladyos-admin',
          "#{dashboard_path}: #{env_name} must reference Secret miladyos-admin")
    check(errors, ref.is_a?(Hash) && ref['key'] == secret_key,
          "#{dashboard_path}: #{env_name} must reference the #{secret_key} key")
  end
end

dashboard_ingress_path = 'deploy/miladyos-self/miladyos-ingress.yaml'
dashboard_ingress = parsed.fetch(dashboard_ingress_path, []).find do |doc|
  doc.is_a?(Hash) && doc['kind'] == 'Ingress'
end

if dashboard_ingress
  annotations = dig_value(dashboard_ingress, 'metadata', 'annotations') || {}
  check(errors, annotations['nginx.ingress.kubernetes.io/enable-access-log'] == 'true',
        "#{dashboard_ingress_path}: dashboard ingress must enable access logging")
  check(errors, annotations['nginx.ingress.kubernetes.io/force-ssl-redirect'] == 'true',
        "#{dashboard_ingress_path}: dashboard ingress must force HTTPS")

  hosts = Array(dig_value(dashboard_ingress, 'spec', 'rules')).map { |rule| rule['host'] }.compact
  tls_hosts = []
  Array(dig_value(dashboard_ingress, 'spec', 'tls')).each do |tls|
    secret = tls['secretName'].to_s
    entry_hosts = Array(tls['hosts']).compact
    tls_hosts.concat(entry_hosts)
    entry_hosts.each do |host|
      expected_prefix = host.tr('.', '-')
      check(errors, secret.start_with?(expected_prefix),
            "#{dashboard_ingress_path}: tls secretName #{secret.inspect} does not match host #{host.inspect} " \
            "(expected a name starting with #{expected_prefix})")
    end
  end

  hosts.each do |host|
    check(errors, tls_hosts.include?(host),
          "#{dashboard_ingress_path}: host #{host.inspect} is not covered by a TLS entry")
  end
else
  errors << "#{dashboard_ingress_path}: could not find an Ingress document"
end

# ---------------------------------------------------------------------------
# 5. The operator procedure must exist where the values file points.
# ---------------------------------------------------------------------------
readme_path = 'deploy/monitoring/README.md'
readme = File.exist?(File.join(ROOT, readme_path)) ? File.read(File.join(ROOT, readme_path)) : ''
check(errors, readme.include?('grafana-admin') && readme.include?('grafana-basic-auth'),
      "#{readme_path}: missing the operator-owned Secret creation procedure")

if errors.empty?
  puts "monitoring-security: OK (#{parsed.length} YAML files parsed, #{yaml_paths.length} scanned)"
  exit 0
end

errors.each { |message| warn "FAIL: #{message}" }
warn "monitoring-security: FAILED (#{errors.length} finding(s))"
exit 1
RUBY
