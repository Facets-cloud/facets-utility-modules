locals {
  # spec.release.image can be either:
  # 1. A simple string: "gcr.io/project/app:v1.0"
  # 2. An object: { url = "gcr.io/project/app:v1.0", build_id = "abc123" }
  release_image = lookup(var.values.spec.release, "image", "NOT_FOUND")

  # Detect if image is an object (has "url" key) or a simple string
  image_id = try(local.release_image.url, local.release_image)

  # If object schema, use build_id from object; otherwise empty string
  build_id = try(local.release_image.build_id, "")

  advanced_config_values       = lookup(local.advanced_config, "values", {})
  kubernetes_node_pool_details = lookup(var.inputs, "kubernetes_node_pool_details", {})
  common_advanced              = lookup(lookup(var.values, "advanced", {}), "common", {})
  all_secrets_in               = lookup(local.common_advanced, "include_common_env_secrets", false) ? var.environment.secrets : {}
  # environment.secrets can arrive as one sensitive map. Rebuild it from its key names so each value keeps its own
  # mark but the map itself is not marked; a marked map would mark every env entry derived from it, plain ones too.
  all_secrets                   = { for k in try(nonsensitive(keys(local.all_secrets_in)), keys(local.all_secrets_in)) : k => local.all_secrets_in[k] }
  advanced_config               = lookup(local.common_advanced, "app_chart", {})
  spec_environment_variables_in = lookup(var.values.spec, "env", {})
  global_variables_in           = lookup(var.environment, "global_variables", {})
  # A null env, sidecars or init_containers (optional attribute left unset by the caller) counts as empty, as on 2.0:
  # keys(null) fails, so each rebuild below falls back to [].
  # Every env source is rebuilt from its key names: a map passed as one sensitive value would otherwise lose that
  # mark on its values when iterated (HCL unmarks the iterator), and a secret could be classified as plain.
  # Rebuilt, each value carries the map's mark, so every value of a wholly sensitive map counts as secret.
  # No jsonencode/jsondecode round trip here: it turns one sensitive value into a wholly sensitive map.
  common_environment_variables_keys = lookup(local.common_advanced, "include_common_env_variables", false) ? try(nonsensitive(keys(lookup(var.environment, "common_environment_variables", {}))), keys(lookup(var.environment, "common_environment_variables", {}))) : []
  common_environment_variables      = { for k in local.common_environment_variables_keys : k => var.environment.common_environment_variables[k] }
  spec_environment_variables        = { for k in try(nonsensitive(keys(local.spec_environment_variables_in)), keys(local.spec_environment_variables_in), []) : k => local.spec_environment_variables_in[k] }
  global_variables                  = { for k in try(nonsensitive(keys(local.global_variables_in)), keys(local.global_variables_in)) : k => local.global_variables_in[k] }
  env_vars                          = merge(local.common_environment_variables, local.spec_environment_variables)
  deployment_id                     = lookup(local.common_advanced, "pass_deployment_id", false) ? var.environment.deployment_id : ""
  taints                            = lookup(local.kubernetes_node_pool_details, "taints", [])
  # metadata/labels can be present but null (optional attributes on the caller side); lookup() on null fails.
  chart_name = try(coalesce(var.values.metadata.labels.resourceName, var.chart_name), var.chart_name)
  parsed_taints = [
    for taint in local.taints : {
      key      = taint.key
      value    = taint.value
      effect   = taint.effect
      operator = "Equal"
    }
  ]
  tolerations = lookup(local.advanced_config_values, "tolerations", {})
  node_selector = merge(
    lookup(local.advanced_config_values, "node_selector", {}),
    lookup(local.kubernetes_node_pool_details, "node_selector", {})
  )
  build_id_env = lookup(local.advanced_config_values, "include_build_id_env", false) ? { BUILD_ID = local.build_id } : {}
  adv_tolerations = [
    for toleration_key, toleration in local.tolerations :
    {
      key      = toleration.key
      operator = toleration.operator
      effect   = toleration.effect
      value    = toleration.value
    }
  ]
  all_tolerations = distinct(concat(local.adv_tolerations, local.parsed_taints, lookup(var.environment, "default_tolerations", [])))

  size = lookup(lookup(var.values.spec, "runtime", {}), "size", {
    cpu          = "1000m"
    cpu_limit    = "1000m"
    memory       = "1000Mi"
    memory_limit = "1000Mi"
  })

  cpu          = lookup(local.size, "cpu", "1000m")
  cpu_limit    = lookup(local.size, "cpu_limit", local.cpu)
  memory       = lookup(local.size, "memory", "1000Mi")
  memory_limit = lookup(local.size, "memory_limit", local.memory)

  processed_size = {
    cpu          = local.cpu
    cpu_limit    = local.cpu_limit
    memory       = local.memory
    memory_limit = local.memory_limit
  }

  type           = lookup(var.values.spec, "type", "application")
  pvcs           = lookup(var.values.spec, "persistent_volume_claims", {})
  instance_count = lookup(lookup(var.values.spec, "runtime", {}), "instance_count", 1)
  sts_pvcs = local.type == "statefulset" ? merge(slice(flatten([
    for idx in range(local.instance_count) : {
      for pvc_name, pvc_spec in local.pvcs : "${pvc_name}-vol-${var.chart_name}-${idx}" => merge(pvc_spec, { index = idx })
  }]), 0, local.instance_count)...) : {}

  pod_distribution    = lookup(local.advanced_config_values, "pod_distribution", {})
  sidecars_raw        = lookup(var.values.spec, "sidecars", lookup(local.advanced_config_values, "sidecars", {}))
  init_containers_raw = lookup(var.values.spec, "init_containers", lookup(local.advanced_config_values, "init_containers", {}))
  # Rebuilt by key names at the map and the container level: if the caller passes the whole map (or one container) as one
  # sensitive value, iterating it would unmark its env values and their secrets would count as plain.
  sidecars_in        = { for n in try(nonsensitive(keys(local.sidecars_raw)), keys(local.sidecars_raw), []) : n => { for a in try(nonsensitive(keys(local.sidecars_raw[n])), keys(local.sidecars_raw[n]), []) : a => local.sidecars_raw[n][a] } }
  init_containers_in = { for n in try(nonsensitive(keys(local.init_containers_raw)), keys(local.init_containers_raw), []) : n => { for a in try(nonsensitive(keys(local.init_containers_raw[n])), keys(local.init_containers_raw[n]), []) : a => local.init_containers_raw[n][a] } }
  # Container env maps rebuilt per key, same reason as the env sources below. The `for e in ...` adds `env` only when the
  # container has it, so a container without env keeps its exact shape (a ternary would mix two object types).
  sidecars        = { for name, c in local.sidecars_in : name => merge(c, { for e in(contains(keys(c), "env") ? ["env"] : []) : e => { for k in try(nonsensitive(keys(c.env)), keys(c.env), []) : k => c.env[k] } }) }
  init_containers = { for name, c in local.init_containers_in : name => merge(c, { for e in(contains(keys(c), "env") ? ["env"] : []) : e => { for k in try(nonsensitive(keys(c.env)), keys(c.env), []) : k => c.env[k] } }) }
  exclude_env_and_secret_values = try(
    var.values.advanced.common.app_chart.values.exclude_env_and_secret_values,
    []
  )

  # Exclude filter. It runs only when an exclude list is set: the `if` would otherwise read every value, and a value
  # not known yet during plan (an output of a resource created in the same release) would make the whole key set
  # unknown. try(nonsensitive(v), v) compares the value without marking the filter result sensitive (a sensitive
  # condition marks the whole map and hides every env diff in the plan).
  filtered_env_vars = {
    for k, v in local.env_vars : k => v
    if(length(local.exclude_env_and_secret_values) == 0 ? true : !contains(local.exclude_env_and_secret_values, try(nonsensitive(v), v)))
  }

  filtered_all_secrets = {
    for k, v in local.all_secrets : k => v
    if(length(local.exclude_env_and_secret_values) == 0 ? true : !contains(local.exclude_env_and_secret_values, try(nonsensitive(v), v)))
  }

  chart_env = merge(
    local.global_variables,
    local.filtered_env_vars,
    local.build_id_env,
    local.filtered_all_secrets,
    length(local.deployment_id) > 0 ? { deployment_id = local.deployment_id } : {}
  )

  # How env reaches helm:
  # - Plain values go to `values`, so their diffs stay readable in plans.
  # - Secret values go only through set_sensitive, all in ONE entry (secret_env_blob below), masked in the plan and in
  #   helm_release.metadata.
  # - The chart puts them in two Secrets: <name>-secret (main container) and, only when a sidecar or init container has
  #   secret env, <name>-secret-containers (data keys <sidecars|init_containers>.<container>.<key>). The pod spec only
  #   refers to them, so no secret shows in the rendered manifest either (helm provider `experiments.manifest`).
  # - Secret = issensitive() where it exists (TF >= 1.8, OpenTofu); can(nonsensitive()) on older TF.
  #   On TF 1.7.x nonsensitive() accepts plain values, so plain env would be treated as secret there (masked, not leaked).
  # - Keys are sent as they are. The chart renames dotted ones (upper | replace "." "_" unless allow_dots_in_env) while it
  #   renders; renaming a secret key here would change the key order, and with it the pod template, against 2.0.
  allow_dots_in_env = lookup(local.adv_values, "allow_dots_in_env", false)
  env_plain         = { for k, v in local.chart_env : k => v if !try(issensitive(v), can(nonsensitive(v))) }
  main_secret_env   = { for k, v in local.chart_env : k => v if try(issensitive(v), can(nonsensitive(v))) }

  extra_containers = {
    sidecars        = local.sidecars
    init_containers = local.init_containers
  }
  safe_sidecars        = { for name, c in local.sidecars : name => merge(c, { for e in(contains(keys(c), "env") ? ["env"] : []) : e => { for k, v in c.env : k => v if !try(issensitive(v), can(nonsensitive(v))) } }) }
  safe_init_containers = { for name, c in local.init_containers : name => merge(c, { for e in(contains(keys(c), "env") ? ["env"] : []) : e => { for k, v in c.env : k => v if !try(issensitive(v), can(nonsensitive(v))) } }) }

  # Containers declared under advanced.common.app_chart.values keep rendering next to the spec ones (as on master);
  # only their env is split the same way.
  adv_common         = lookup(lookup(var.values, "advanced", {}), "common", {})
  adv_chart          = lookup(local.adv_common, "app_chart", {})
  adv_values         = lookup(local.adv_chart, "values", {})
  adv_containers_raw = { for kind in ["sidecars", "init_containers"] : kind => lookup(local.adv_values, kind, {}) }
  adv_containers_in = {
    for kind, raw in local.adv_containers_raw : kind => {
      for n in try(nonsensitive(keys(raw)), keys(raw), []) : n => { for a in try(nonsensitive(keys(raw[n])), keys(raw[n]), []) : a => raw[n][a] }
    }
  }
  adv_containers = {
    for kind in ["sidecars", "init_containers"] : kind => {
      for name, c in local.adv_containers_in[kind] : name => merge(c, { for e in(contains(keys(c), "env") ? ["env"] : []) : e => { for k in try(nonsensitive(keys(c.env)), keys(c.env), []) : k => c.env[k] } })
    }
  }
  safe_adv_containers = {
    for kind, cs in local.adv_containers : kind => {
      for name, c in cs : name => merge(c, { for e in(contains(keys(c), "env") ? ["env"] : []) : e => { for k, v in c.env : k => v if !try(issensitive(v), can(nonsensitive(v))) } })
    }
  }
  # Secret env of each container, by key. An advanced container's key that the spec container of the same name also sets
  # is left to the spec one (the later values block wins on master).
  container_secret_env = {
    for kind, cs in local.extra_containers : kind => {
      for name in setunion(keys(cs), keys(local.adv_containers[kind])) : name => merge(
        {
          for k, v in lookup(lookup(local.adv_containers[kind], name, {}), "env", {}) : k => v
          if try(issensitive(v), can(nonsensitive(v))) && !contains(keys(lookup(lookup(cs, name, {}), "env", {})), k)
        },
        { for k, v in lookup(lookup(cs, name, {}), "env", {}) : k => v if try(issensitive(v), can(nonsensitive(v))) }
      )
    }
  }

  # var.values with every env map reduced to its plain part. The exclude list is dropped: no template reads it, and it
  # can hold secret values (it would print in plain text, or mark the whole values sensitive).
  safe_values = merge(var.values, {
    spec = merge(var.values.spec, { env = {}, sidecars = local.safe_sidecars, init_containers = local.safe_init_containers })
    advanced = merge(lookup(var.values, "advanced", {}), {
      common = merge(local.adv_common, {
        app_chart = merge(local.adv_chart, {
          values = merge({ for k, v in local.adv_values : k => v if k != "exclude_env_and_secret_values" }, local.safe_adv_containers)
        })
      })
    })
  })

  # The one set_sensitive value: every secret env value, as strings. The chart decodes it (app-chart.secretEnv).
  # Base64 has no character the helm --set parser treats specially, so no escaping is needed.
  secret_env_blob = sensitive(base64encode(jsonencode({
    main            = { for k, v in local.main_secret_env : k => v == null ? "" : tostring(v) }
    sidecars        = { for name, env in local.container_secret_env.sidecars : name => { for k, v in env : k => v == null ? "" : tostring(v) } }
    init_containers = { for name, env in local.container_secret_env.init_containers : name => { for k, v in env : k => v == null ? "" : tostring(v) } }
  })))

  # Reviewer label => secret value: the key as the caller wrote it for main env, <kind>/<container>/<key> for sidecars
  # and init containers. Not the renamed key: a.b and A_B would both become A_B and collide.
  secret_env_by_label = merge(local.main_secret_env, flatten([
    for kind, cs in local.container_secret_env : [
      for name, env in cs : { for k, v in env : "${kind}/${name}/${k}" => v }
    ]
  ])...)
}

resource "helm_release" "app-chart" {
  depends_on = [module.sts-pvc]

  name             = "${var.chart_name}-app-chart"
  chart            = "${path.module}/app-chart"
  namespace        = var.namespace
  version          = "0.3.0"
  create_namespace = var.namespace == "default" ? false : true
  timeout          = lookup(local.advanced_config, "timeout", 300)
  wait             = lookup(local.advanced_config, "wait", false)
  atomic           = lookup(local.advanced_config, "atomic", false)
  max_history      = 10
  cleanup_on_fail  = lookup(local.advanced_config, "cleanup_on_fail", true)
  # Provider 3.x saves nothing in state when a first install fails, but the failed Helm release stays in the cluster, so a
  # retry would stop with "cannot re-use a name that is still in use". replace lets an install reuse the name only when
  # the existing release is failed or uninstalled; a deployed release with the same name still makes the install fail.
  replace = true
  values = [
    yamlencode(local.safe_values),
    yamlencode({
      metadata = {
        name        = var.chart_name
        annotations = merge(var.annotations, { buildId = local.build_id })
        labels      = var.labels
      }
      spec = {
        release = {
          image = local.image_id
        }
        runtime = merge(
          lookup(var.values.spec, "runtime", {}),
          {
            size = local.processed_size
          }
        )
      }
    }),
    yamlencode({
      spec = {
        env = local.env_plain
      }
    }),
    yamlencode({
      advanced = {
        common = {
          app_chart = {
            values = {
              tolerations      = local.all_tolerations
              node_selector    = local.node_selector
              pod_distribution = local.pod_distribution
              init_containers  = local.safe_init_containers
              sidecars         = local.safe_sidecars
            }
          }
        }
      }
    })
  ]

  # helm provider 3.x: set_sensitive is a list attribute, not a block.
  # Always exactly this one entry, also with no secrets. After a failed upgrade the provider masks metadata.values with
  # the set_sensitive names of the previous state, so a name that release did not have would print in the next plan.
  set_sensitive = [
    {
      name  = "secret_env_blob"
      value = local.secret_env_blob
      type  = "string"
    }
  ]
}

module "sts-pvc" {
  for_each = local.sts_pvcs

  source          = "github.com/Facets-cloud/facets-utility-modules//pvc"
  name            = each.key
  namespace       = var.namespace
  access_modes    = [each.value.access_mode]
  volume_size     = each.value.storage_size
  provisioned_for = "${var.chart_name}-app-chart-${each.value.index}"
  instance_name   = local.chart_name
  kind            = "service"
  additional_labels = merge({
    "app"                        = var.chart_name
    "app.kubernetes.io/name"     = var.chart_name
    "app.kubernetes.io/instance" = "${var.chart_name}-app-chart"
  }, var.labels)
  cloud_tags = var.environment.cloud_tags
}

# Plan-only view of the secret env: one line per key, value shown as (sensitive value).
# set_sensitive is one opaque entry; this map shows by key which secret was added/changed/removed.
# Stores a hash, not the secret.
resource "terraform_data" "sensitive_env_keys" {
  triggers_replace = {
    for label, v in local.secret_env_by_label : label => sensitive(sha256(v == null ? "" : tostring(v)))
  }
}
