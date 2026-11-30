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
  all_secrets                  = lookup(local.common_advanced, "include_common_env_secrets", false) ? var.environment.secrets : {}
  advanced_config              = lookup(local.common_advanced, "app_chart", {})
  common_environment_variables = jsondecode(lookup(local.common_advanced, "include_common_env_variables", false) ? jsonencode(var.environment.common_environment_variables) : jsonencode({}))
  spec_environment_variables   = lookup(var.values.spec, "env", {})
  env_vars                     = merge(local.common_environment_variables, local.spec_environment_variables)
  deployment_id                = lookup(local.common_advanced, "pass_deployment_id", false) ? var.environment.deployment_id : ""
  taints                       = lookup(local.kubernetes_node_pool_details, "taints", [])
  chart_name                   = lookup(lookup(lookup(var.values, "metadata", {}), "labels", {}), "resourceName", var.chart_name)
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

  pod_distribution = lookup(local.advanced_config_values, "pod_distribution", {})
  sidecars         = lookup(var.values.spec, "sidecars", lookup(local.advanced_config_values, "sidecars", {}))
  init_containers  = lookup(var.values.spec, "init_containers", lookup(local.advanced_config_values, "init_containers", {}))
  exclude_env_and_secret_values = try(
    var.values.advanced.common.app_chart.values.exclude_env_and_secret_values,
    []
  )

  filtered_env_vars = {
    for k, v in local.env_vars :
    k => v
    # Branch on sensitivity so the filter result is never a sensitive bool; a sensitive
    # condition would mark the whole map and hide every env diff in the plan.
    if(can(nonsensitive(v)) ? !contains(local.exclude_env_and_secret_values, nonsensitive(v)) : !contains(local.exclude_env_and_secret_values, v))
  }

  filtered_all_secrets = {
    for k, v in local.all_secrets :
    k => v
    # Branch on sensitivity so the filter result is never a sensitive bool; a sensitive
    # condition would mark the whole map and hide every env diff in the plan.
    if(can(nonsensitive(v)) ? !contains(local.exclude_env_and_secret_values, nonsensitive(v)) : !contains(local.exclude_env_and_secret_values, v))
  }

  chart_env = merge(
    lookup(var.environment, "global_variables", {}),
    local.filtered_env_vars,
    local.build_id_env,
    local.filtered_all_secrets,
    length(local.deployment_id) > 0 ? { deployment_id = local.deployment_id } : {}
  )
  # Plain env stays in `values` (diff visible in plans). Sensitive env goes through set_sensitive,
  # which the helm provider masks in the plan and cloaks in helm_release.metadata.
  # ponytail: can(nonsensitive(v)) is issensitive() for TF < 1.8 (runner pinned to 1.5.7)
  env_plain  = { for k, v in local.chart_env : k => v if !can(nonsensitive(v)) }
  # Keys get the chart's own rename (templates/secrets.yaml: upper | replace "." "_") here, so a dotted
  # key still reaches the pod under the same name and its set_sensitive path has no "." to break the cloak.
  env_secret = { for k, v in local.chart_env : upper(replace(k, ".", "_")) => tostring(v) if can(nonsensitive(v)) }

  # Same split for sidecar and init container env.
  extra_containers = {
    sidecars        = local.sidecars
    init_containers = local.init_containers
  }
  extra_env_secret = {
    for kind, cs in local.extra_containers : kind => {
      for name, c in cs : name => { for k, v in lookup(c, "env", {}) : k => tostring(v) if can(nonsensitive(v)) }
    }
  }
  safe_sidecars        = { for name, c in local.sidecars : name => merge(c, { env = { for k, v in lookup(c, "env", {}) : k => v if !can(nonsensitive(v)) } }) }
  safe_init_containers = { for name, c in local.init_containers : name => merge(c, { env = { for k, v in lookup(c, "env", {}) : k => v if !can(nonsensitive(v)) } }) }

  # var.values with every env map reduced to its plain part (secrets reach helm only via set_sensitive).
  adv_common = lookup(lookup(var.values, "advanced", {}), "common", {})
  adv_chart  = lookup(local.adv_common, "app_chart", {})
  adv_values = lookup(local.adv_chart, "values", {})
  # Containers declared under advanced.common.app_chart.values keep rendering next to the spec ones (as on master);
  # only their env is split the same way.
  adv_containers = {
    sidecars        = lookup(local.adv_values, "sidecars", {})
    init_containers = lookup(local.adv_values, "init_containers", {})
  }
  safe_adv_containers = {
    for kind, cs in local.adv_containers : kind => {
      for name, c in cs : name => merge(c, { env = { for k, v in lookup(c, "env", {}) : k => v if !can(nonsensitive(v)) } })
    }
  }
  # Secret env of advanced containers, minus keys the spec container of the same name sets
  # (the spec value wins on master, because the later values block overrides it).
  adv_env_secret = {
    for kind, cs in local.adv_containers : kind => {
      for name, c in cs : name => {
        for k, v in lookup(c, "env", {}) : k => tostring(v)
        if can(nonsensitive(v)) && !contains(keys(lookup(lookup(local.extra_containers[kind], name, {}), "env", {})), k)
      }
    }
  }
  safe_values = merge(var.values, {
    spec = merge(var.values.spec, { env = {}, sidecars = local.safe_sidecars, init_containers = local.safe_init_containers })
    advanced = merge(lookup(var.values, "advanced", {}), {
      common = merge(local.adv_common, {
        app_chart = merge(local.adv_chart, {
          values = merge(local.adv_values, local.safe_adv_containers)
        })
      })
    })
  })

  # helm --set path => secret value, and a reviewer label per path (key names are not secret).
  sensitive_sets = merge(
    { for k in try(nonsensitive(keys(local.env_secret)), keys(local.env_secret)) : "spec.env.${k}" => local.env_secret[k] },
    merge(flatten([
      for kind, cs in merge(local.adv_env_secret, {}) : [
        for name, envs in cs : {
          for k in try(nonsensitive(keys(envs)), keys(envs)) : "advanced.common.app_chart.values.${kind}.${name}.env.${k}" => envs[k]
        }
      ]
    ])...),
    merge(flatten([
      for kind, cs in local.extra_env_secret : [
        for name, envs in cs : {
          for k in try(nonsensitive(keys(envs)), keys(envs)) : "advanced.common.app_chart.values.${kind}.${name}.env.${k}" => envs[k]
        }
      ]
    ])...)
  )
  sensitive_paths = toset(try(nonsensitive(keys(local.sensitive_sets)), keys(local.sensitive_sets)))
  sensitive_labels = {
    for p in local.sensitive_paths : (
      startswith(p, "spec.env.") ? trimprefix(p, "spec.env.") : format("%s/%s/%s", split(".", p)[4], split(".", p)[5], split(".", p)[7])
    ) => p
  }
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
  values = [
    yamlencode(local.safe_values),
    yamlencode({
      metadata = {
        name        = var.chart_name
        annotations = merge(var.annotations, { buildId = local.build_id })
        labels = var.labels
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

  dynamic "set_sensitive" {
    # Key names are not secret; iterate them so a whole-map sensitive mark does not block for_each.
    for_each = local.sensitive_paths
    content {
      name = set_sensitive.value
      # helm --set parser: escape \ first, then , and {
      value = replace(replace(replace(local.sensitive_sets[set_sensitive.value], "\\", "\\\\"), ",", "\\,"), "{", "\\{")
      type  = "string"
    }
  }

  lifecycle {
    precondition {
      # The provider cloaks metadata by splitting the path on "."; a dotted key would not be cloaked.
      condition     = alltrue([for p in local.sensitive_paths : can(regex("^[A-Za-z0-9_-]+$", element(split(".", p), length(split(".", p)) - 1))) && length(split(".", p)) == (startswith(p, "spec.env.") ? 3 : 8)])
      error_message = "Sensitive env keys and the names of containers with sensitive env must match ^[A-Za-z0-9_-]+$ so the helm provider can cloak them."
    }
  }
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
# A set_sensitive block hides its key name too, so this is where reviewers see which secret was added/changed/removed.
# Stores a hash, not the secret.
resource "terraform_data" "sensitive_env_keys" {
  triggers_replace = { for label, p in local.sensitive_labels : label => sensitive(sha256(local.sensitive_sets[p])) }
}
