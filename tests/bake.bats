#!/usr/bin/env bats

load helpers

@test "bake builds the default target from a JSON definition" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/default
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=passed
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-test:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-test:latest

  expect_output "passed"
}

@test "bake rejects invalid JSON definition" {
  local config=${TEST_SCRATCH_DIR}/invalid-bake.json

  # Deliberately missing the closing brace to test JSON parser error handling.
  cat > "$config" << _EOF
{
  "target": {
    "frontend": {}
_EOF

  run_buildah 125 bake -f "$config"
  expect_output --substring "parsing Bake definition"
}

@test "bake rejects unknown target" {
  local config=${TEST_SCRATCH_DIR}/unknown-target-bake.json

  cat > "$config" << _EOF
{
  "target": {
    "frontend": {
      "context": ".",
      "dockerfile": "Containerfile"
    }
  }
}
_EOF

  run_buildah 125 bake -f "$config" unknown

  expect_output --substring 'bake target "unknown" not found'
}

@test "bake builds targets selected through a group" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/group
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=group
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "group": {
    "release": {
      "targets": ["frontend"]
    }
  },
  "target": {
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-group-test:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json" release

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-group-test:latest

  expect_output "group"
}

@test "bake builds multiple targets selected through a group" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/multiple
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "group": {
    "default": {
      "targets": ["frontend", "backend"]
    }
  },
  "target": {
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-multiple-frontend:latest"]
    },
    "backend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-multiple-backend:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image localhost/bake-multiple-frontend:latest
  run_buildah 0 inspect --type image localhost/bake-multiple-backend:latest
}

@test "bake builds multiple explicitly requested targets" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/explicit
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-explicit-frontend:latest"]
    },
    "backend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-explicit-backend:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json" frontend backend

  run_buildah 0 inspect --type image localhost/bake-explicit-frontend:latest
  run_buildah 0 inspect --type image localhost/bake-explicit-backend:latest
}

@test "bake builds a target only once when selected through multiple groups" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/duplicate
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "group": {
    "first": {
      "targets": ["frontend"]
    },
    "second": {
      "targets": ["frontend"]
    }
  },
  "target": {
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-duplicate-frontend:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json" first second

  local build_count
  build_count=$(printf '%s\n' "$output" |
    awk '/COMMIT localhost\/bake-duplicate-frontend:latest/ { count++ }
      END { print count + 0 }')

  [[ "$build_count" -eq 1 ]]
}

@test "bake passes build arguments and target stage to the build" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/args-target
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch AS base
LABEL bake-stage=base

FROM scratch AS selected
ARG BAKE_VALUE
LABEL bake-stage=selected
LABEL bake-value=\${BAKE_VALUE}
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "target": "selected",
      "args": {
        "BAKE_VALUE": "passed"
      },
      "tags": ["localhost/bake-args-target:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-stage" }}' \
    localhost/bake-args-target:latest
  expect_output "selected"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-value" }}' \
    localhost/bake-args-target:latest
  expect_output "passed"
}

@test "bake leaves null build arguments unset" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/null-args
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
ARG BAKE_VALUE=containerfile-default
LABEL bake-value=\${BAKE_VALUE}
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": null
      },
      "tags": ["localhost/bake-null-args:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-value" }}' \
    localhost/bake-null-args:latest

  expect_output "containerfile-default"
}

@test "bake resolves relative context and Dockerfile paths" {
  # Bake resolves relative context paths from the working directory,
  # and Dockerfile paths relative to the target's context.
  # https://docs.docker.com/build/bake/targets/#target-properties
  local contextdir=${TEST_SCRATCH_DIR}/bake/relative-paths
  mkdir -p "$contextdir/context/nested"

  cat > "$contextdir/context/nested/Containerfile" << _EOF
FROM scratch
LABEL bake-test=relative-paths
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "context",
      "dockerfile": "nested/Containerfile",
      "tags": ["localhost/bake-relative-paths:latest"]
    }
  }
}
_EOF

  cd "$contextdir"

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-relative-paths:latest

  expect_output "relative-paths"
}

@test "bake inherits target configuration" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherits
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
ARG BAKE_VALUE
LABEL bake-test=\$BAKE_VALUE
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "base": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "inherited"
      }
    },
    "default": {
      "inherits": ["base"],
      "tags": ["localhost/bake-inherits:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-inherits:latest

  expect_output "inherited"
}

@test "bake builds targets selected through nested groups" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/nested-groups
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=nested-group
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "group": {
    "release": {
      "targets": ["production"]
    },
    "production": {
      "targets": ["frontend"]
    }
  },
  "target": {
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-nested-group:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json" release

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-nested-group:latest

  expect_output "nested-group"
}

@test "bake rejects cyclic group references" {
  local config=${TEST_SCRATCH_DIR}/cyclic-groups-bake.json

  cat > "$config" << _EOF
{
  "group": {
    "first": {
      "targets": ["second"]
    },
    "second": {
      "targets": ["first"]
    }
  },
  "target": {
    "frontend": {
      "context": "."
    }
  }
}
_EOF

  run_buildah 125 bake -f "$config" first

  expect_output --substring 'bake group "first" has a cycle'
}

@test "bake child target overrides inherited build arguments" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherits-override
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
ARG BAKE_VALUE
LABEL bake-value=\$BAKE_VALUE
_EOF

  # Bake merges inherited target attributes with the child target's
  # attributes. The child value overrides the inherited value.
  # https://docs.docker.com/build/bake/reference/#targetinherits
  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "base": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "inherited"
      }
    },
    "default": {
      "inherits": ["base"],
      "args": {
        "BAKE_VALUE": "overridden"
      },
      "tags": ["localhost/bake-inherits-override:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-value" }}' \
    localhost/bake-inherits-override:latest

  expect_output "overridden"
}


@test "bake merges build arguments from inherited targets" {
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherited-build-args
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine
ARG BASE_VALUE
ARG CHILD_VALUE
LABEL base-value="$BASE_VALUE" child-value="$CHILD_VALUE"
EOF

  cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "target": {
    "base": {
      "context": ".",
      "dockerfile": "Containerfile",
      "args": {
        "BASE_VALUE": "from-parent"
      }
    },
    "default": {
      "inherits": ["base"],
      "args": {
        "CHILD_VALUE": "from-child"
      },
      "tags": ["localhost/bake-inherited-build-args:latest"]
    }
  }
}
EOF

  (
    cd "$contextdir"
    run_buildah 0 bake -f docker-bake.json
  )

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "base-value" }}' \
    localhost/bake-inherited-build-args:latest
  expect_output "from-parent"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "child-value" }}' \
    localhost/bake-inherited-build-args:latest
  expect_output "from-child"
}

@test "bake later inherited target takes precedence" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherits-parents
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
ARG BAKE_VALUE
LABEL bake-value=\$BAKE_VALUE
_EOF

  # When multiple inherited targets define the same attribute, Bake gives
  # precedence to the target appearing last in the inherits list.
  # https://docs.docker.com/build/bake/reference/#targetinherits
  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "first": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "first"
      }
    },
    "second": {
      "args": {
        "BAKE_VALUE": "second"
      }
    },
    "default": {
      "inherits": ["first", "second"],
      "tags": ["localhost/bake-inherits-parents:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-value" }}' \
    localhost/bake-inherits-parents:latest

  expect_output "second"
}

@test "bake child null build argument overrides inherited value" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherits-null-args
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
ARG BAKE_VALUE=containerfile-default
LABEL bake-value=\$BAKE_VALUE
_EOF

  # A null build-argument value leaves the argument unset. This overrides
  # the inherited value, allowing the Containerfile's ARG default to apply.
  # https://docs.docker.com/build/bake/reference/#targetargs
  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "base": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "inherited"
      }
    },
    "default": {
      "inherits": ["base"],
      "args": {
        "BAKE_VALUE": null
      },
      "tags": ["localhost/bake-inherits-null-args:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-value" }}' \
    localhost/bake-inherits-null-args:latest

  expect_output "containerfile-default"
}

@test "bake rejects cyclic target inheritance" {
  local config=${TEST_SCRATCH_DIR}/cyclic-target-inheritance-bake.json

  # A target cannot finish resolving its inherited attributes if its
  # inheritance chain loops back to itself. Bake should reject this cycle.
  cat > "$config" << _EOF
{
  "target": {
    "first": {
      "inherits": ["second"]
    },
    "second": {
      "inherits": ["first"]
    },
    "default": {
      "inherits": ["first"]
    }
  }
}
_EOF

  run_buildah 125 bake -f "$config"

  expect_output --substring 'bake target "first" has an inheritance cycle'
}

@test "bake builds a target for the requested platform" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/platform
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=platform
_EOF

  # Bake's platforms attribute selects the platform for the resulting image.
  # https://docs.docker.com/build/bake/reference/#targetplatforms
  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "platforms": ["linux/arm64"],
      "tags": ["localhost/bake-platform:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format '{{.OCIv1.Architecture}}' \
    localhost/bake-platform:latest

  expect_output "arm64"
}

# Bake intentionally follows Buildx's Dockerfile default, not Buildah's
# Containerfile-first discovery used by buildah build/bud.
@test "bake defaults to Dockerfile when both files exist" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/dockerfile-default
  mkdir -p "$contextdir"

  cat > "$contextdir/Dockerfile" << _EOF
FROM scratch
LABEL bake-test=dockerfile-default
_EOF

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=containerfile-default
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "tags": ["localhost/bake-dockerfile-default:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-dockerfile-default:latest

  expect_output "dockerfile-default"
}

@test "bake uses explicitly configured Dockerfile when both files exist" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/dockerfile-explicit
  mkdir -p "$contextdir"

  cat > "$contextdir/Dockerfile" << _EOF
FROM scratch
LABEL bake-test=dockerfile-explicit
_EOF

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=containerfile-default
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Dockerfile",
      "tags": ["localhost/bake-dockerfile-explicit:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-dockerfile-explicit:latest

  expect_output "dockerfile-explicit"
}

@test "bake interpolates variable defaults and references" {
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bud/bake-variable-defaults
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine
ARG BAKE_VALUE
LABEL bake-test="$BAKE_VALUE"
EOF

  cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "BAKE_TEST_A": {
      "default": "${BAKE_TEST_Z}"
    },
    "BAKE_TEST_Z": {
      "default": "default"
    }
  },
  "target": {
    "default": {
      "context": ".",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "${BAKE_TEST_A}"
      },
      "tags": ["localhost/bake-variable-defaults:latest"]
    }
  }
}
EOF

  (cd "$contextdir" && run_buildah 0 bake -f docker-bake.json)

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-variable-defaults:latest
  expect_output "default"
}

@test "bake allows environment variables to override defaults" {
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bud/bake-variable-environment
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine
ARG BAKE_VALUE
LABEL bake-test="$BAKE_VALUE"
EOF

  cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "BAKE_TEST_VALUE": {
      "default": "default"
    }
  },
  "target": {
    "default": {
      "context": ".",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "${BAKE_TEST_VALUE}"
      },
      "tags": ["localhost/bake-variable-environment:latest"]
    }
  }
}
EOF

  (
    cd "$contextdir"
    BAKE_TEST_VALUE=environment run_buildah 0 bake -f docker-bake.json
  )

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-variable-environment:latest
  expect_output "environment"
}

@test "bake can disable environment variable lookup" {
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bud/bake-variable-disable-environment
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine
ARG BAKE_VALUE
LABEL bake-test="$BAKE_VALUE"
EOF

  cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "BAKE_TEST_VALUE": {
      "default": "default"
    }
  },
  "target": {
    "default": {
      "context": ".",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "${BAKE_TEST_VALUE}"
      },
      "tags": ["localhost/bake-variable-disable-environment:latest"]
    }
  }
}
EOF

  (
    cd "$contextdir"
    BUILDX_BAKE_DISABLE_VARS_ENV_LOOKUP=1 BAKE_TEST_VALUE=environment run_buildah 0 bake -f docker-bake.json
  )

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-variable-disable-environment:latest
  expect_output "default"
}

@test "bake preserves escaped variable references" {
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bud/bake-variable-escaped
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine
ARG BAKE_VALUE
LABEL bake-test="$BAKE_VALUE"
EOF

  cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "target": {
    "default": {
      "context": ".",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "$${BAKE_TEST_VALUE}"
      },
      "tags": ["localhost/bake-variable-escaped:latest"]
    }
  }
}
EOF

  (cd "$contextdir" && run_buildah 0 bake -f docker-bake.json)

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-variable-escaped:latest
  expect_output '${BAKE_TEST_VALUE}'
}

@test "bake rejects invalid variable definitions and references" {
  local contextdir=${TEST_SCRATCH_DIR}/bud/bake-variable-errors
  mkdir -p "$contextdir"

  # The variable has no default and is deliberately unset.
  unset BAKE_TEST_MISSING
  cat > "$contextdir/missing.json" <<'EOF'
{
  "variable": {
    "BAKE_TEST_MISSING": {}
  },
  "target": {
    "default": {
      "args": {
        "VALUE": "${BAKE_TEST_MISSING}"
      }
    }
  }
}
EOF

  run_buildah 125 bake -f "$contextdir/missing.json"
  [[ "$output" == *'unknown Bake variable "BAKE_TEST_MISSING"'* ]]

  cat > "$contextdir/unknown.json" <<'EOF'
{
  "target": {
    "default": {
      "args": {
        "VALUE": "${BAKE_TEST_UNKNOWN}"
      }
    }
  }
}
EOF

  run_buildah 125 bake -f "$contextdir/unknown.json"
  [[ "$output" == *'unknown Bake variable "BAKE_TEST_UNKNOWN"'* ]]

  cat > "$contextdir/unsupported-type.json" <<'EOF'
{
  "variable": {
    "BAKE_TEST_VALUE": {
      "type": "array",
      "default": ["123"]
    }
  },
  "target": {
    "default": {}
  }
}
EOF

  run_buildah 125 bake -f "$contextdir/unsupported-type.json"
  [[ "$output" == *'only string, bool, and number variables are supported'* ]]

  cat > "$contextdir/circular.json" <<'EOF'
{
  "variable": {
    "BAKE_TEST_A": {
      "default": "${BAKE_TEST_B}"
    },
    "BAKE_TEST_B": {
      "default": "${BAKE_TEST_A}"
    }
  },
  "target": {
    "default": {}
  }
}
EOF

  run_buildah 125 bake -f "$contextdir/circular.json"
  [[ "$output" == *'circular reference'* ]]
}

@test "bake rejects variable defaults that do not match their declared types" {
  local contextdir=${TEST_SCRATCH_DIR}/bud/bake-variable-default-types
  mkdir -p "$contextdir"

  for type in string bool number; do
    case "$type" in
      string)
        default=true
        ;;
      bool)
        default='"true"'
        ;;
      number)
        default='"123"'
        ;;
    esac

    cat > "$contextdir/$type.json" <<EOF
{
  "variable": {
    "BAKE_TEST_VALUE": {
      "type": "$type",
      "default": $default
    }
  },
  "target": {
    "default": {}
  }
}
EOF

    # Normal Bake execution must reject a default with the wrong type.
    run_buildah 125 bake -f "$contextdir/$type.json"
    [[ "$output" == *"default value must be a $type"* ]]

    # Listing variables must perform the same validation.
    run_buildah 125 bake --list=variables -f "$contextdir/$type.json"
    [[ "$output" == *"default value must be a $type"* ]]
  done
}

@test "bake selects the default group when a default target also exists" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/default-group-precedence
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=frontend
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "group": {
    "default": {
      "targets": ["frontend"]
    }
  },
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-default-target:latest"]
    },
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-default-group-frontend:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-default-group-frontend:latest

  expect_output "frontend"

  run_buildah 125 inspect --type image localhost/bake-default-target:latest
}

@test "bake lists targets and groups without building" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/list-targets
  mkdir -p "$contextdir"

  # These contexts deliberately do not exist: --list must not attempt to build.
  cat > "$contextdir/docker-bake.json" << _EOF
{
  "group": {
    "default": {
      "targets": ["frontend", "backend"]
    },
    "release": {
      "description": "Release images",
      "targets": ["backend"]
    },
    "_internal": {
      "targets": ["backend"]
    }
  },
  "target": {
    "backend": {
      "context": "$contextdir/missing-backend",
      "description": "Build the backend"
    },
    "frontend": {
      "context": "$contextdir/missing-frontend"
    },
    "_private": {
      "context": "$contextdir/missing-private"
    }
  }
}
_EOF

  run_buildah 0 bake --list=targets -f "$contextdir/docker-bake.json"

  expect_output --substring "TARGET"
  expect_output --substring "backend"
  expect_output --substring "Build the backend"
  expect_output --substring "default"
  expect_output --substring "backend, frontend"
  expect_output --substring 'Release images \(backend\)'

  if [[ "$output" == *"_internal"* || "$output" == *"_private"* ]]; then
    die "private Bake entries should not be listed"
  fi
}

@test "bake rejects unsupported list types" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/list-invalid
  mkdir -p "$contextdir"

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "frontend": {}
  }
}
_EOF

  run_buildah 125 bake --list=images -f "$contextdir/docker-bake.json"

  expect_output --substring 'unsupported Bake list type "images"'
}

@test "bake selects multiple targets using a wildcard" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/wildcard-targets
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=wildcard
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-frontend:latest"]
    },
    "frontend-debug": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-frontend-debug:latest"]
    },
    "backend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-backend:latest"]
    }
  }
}
_EOF

  # Only targets matching the supplied pattern should be built.
  run_buildah bake -f "$contextdir/docker-bake.json" 'frontend*'

  run_buildah 0 inspect --type image localhost/bake-wildcard-frontend:latest
  run_buildah 0 inspect --type image localhost/bake-wildcard-frontend-debug:latest
  run_buildah 125 inspect --type image localhost/bake-wildcard-backend:latest
}

@test "bake selects targets using a single-character wildcard" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/wildcard-single-character
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=wildcard-single-character
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-question-frontend:latest"]
    },
    "frontent": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-question-frontent:latest"]
    },
    "frontends": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-question-frontends:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json" 'fronten?'

  run_buildah 0 inspect --type image localhost/bake-wildcard-question-frontend:latest
  run_buildah 0 inspect --type image localhost/bake-wildcard-question-frontent:latest
  run_buildah 125 inspect --type image localhost/bake-wildcard-question-frontends:latest
}

@test "bake selects targets using a character-class wildcard" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/wildcard-character-class
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=wildcard-character-class
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-class-frontend:latest"]
    },
    "frontent": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-class-frontent:latest"]
    },
    "frontand": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-class-frontand:latest"]
    },
    "backend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-class-backend:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json" 'fronten[dt]'

  run_buildah 0 inspect --type image localhost/bake-wildcard-class-frontend:latest
  run_buildah 0 inspect --type image localhost/bake-wildcard-class-frontent:latest
  run_buildah 125 inspect --type image localhost/bake-wildcard-class-frontand:latest
  run_buildah 125 inspect --type image localhost/bake-wildcard-class-backend:latest
}

@test "bake selects groups using a wildcard" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/wildcard-group
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=frontend
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "group": {
    "release-frontend": {
      "targets": ["frontend"]
    }
  },
  "target": {
    "frontend": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-wildcard-group:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json" 'release*'

  run_buildah inspect --format '{{index .Docker.Config.Labels "bake-test"}}' localhost/bake-wildcard-group:latest
  expect_output "frontend"
}

@test "bake rejects invalid wildcard patterns" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/invalid-wildcard
  mkdir -p "$contextdir"

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "frontend": {}
  }
}
_EOF

  run_buildah 125 bake -f "$contextdir/docker-bake.json" 'frontend['
  expect_output --substring 'syntax error in pattern'
}

@test "bake sets target labels" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/labels
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "labels": {
        "com.example.name": "frontend",
        "com.example.version": "1.0"
      },
      "tags": ["localhost/bake-labels:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah inspect --format '{{index .Docker.Config.Labels "com.example.name"}}' localhost/bake-labels:latest
  expect_output "frontend"

  run_buildah inspect --format '{{index .Docker.Config.Labels "com.example.version"}}' localhost/bake-labels:latest
  expect_output "1.0"
}

@test "bake merges inherited labels and allows child overrides" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherited-labels
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "base": {
      "labels": {
        "com.example.name": "base",
        "com.example.version": "1.0"
      }
    },
    "child": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "inherits": ["base"],
      "labels": {
        "com.example.name": "child"
      },
      "tags": ["localhost/bake-inherited-labels:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json" child

  run_buildah inspect --format '{{index .Docker.Config.Labels "com.example.name"}}' localhost/bake-inherited-labels:latest
  expect_output "child"

  run_buildah inspect --format '{{index .Docker.Config.Labels "com.example.version"}}' localhost/bake-inherited-labels:latest
  expect_output "1.0"
}

@test "bake child null label overrides an inherited label" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherited-null-label
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM scratch
LABEL com.example.name=dockerfile
EOF

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "base": {
      "labels": {
        "com.example.name": "inherited"
      }
    },
    "child": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "inherits": ["base"],
      "labels": {
        "com.example.name": null
      },
      "tags": ["localhost/bake-inherited-null-label:latest"]
    }
  }
}
EOF

  run_buildah 0 bake -f "$contextdir/docker-bake.json" child

  run_buildah 0 inspect --format '{{index .OCIv1.Config.Labels "com.example.name"}}' \
    localhost/bake-inherited-null-label:latest
  expect_output "dockerfile"
}

@test "bake child target replaces inherited tags" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherited-tags
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM scratch
LABEL bake-test=child
EOF

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "base": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-parent:latest"]
    },
    "child": {
      "inherits": ["base"],
      "tags": ["localhost/bake-child:latest"]
    }
  }
}
EOF

  run_buildah 0 bake -f "$contextdir/docker-bake.json" child

  run_buildah 0 inspect --type image localhost/bake-child:latest
  run_buildah 125 inspect --type image localhost/bake-parent:latest
}

@test "bake interpolates variables in target labels" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/label-variables
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM scratch
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "variable": {
    "VERSION": {
      "default": "1.2.3"
    }
  },
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "labels": {
        "com.example.version": "\${VERSION}"
      },
      "tags": ["localhost/bake-label-variables:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah inspect --format '{{index .Docker.Config.Labels "com.example.version"}}' localhost/bake-label-variables:latest
  expect_output "1.2.3"
}

@test "bake disables the build cache for a target" {
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bake/no-cache
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine
RUN echo cache-test > /cache-test
EOF

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-no-cache:latest"]
    }
  }
}
EOF

  # Populate the layer cache.
  BUILDAH_LAYERS=true run_buildah 0 bake -f "$contextdir/docker-bake.json"

  # Rebuild with no-cache enabled.
  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "no-cache": true,
      "tags": ["localhost/bake-no-cache:latest"]
    }
  }
}
EOF

  BUILDAH_LAYERS=true run_buildah 0 bake -f "$contextdir/docker-bake.json"

  if [[ "$output" == *"Using cache"* ]]; then
    die "Bake target no-cache should prevent using cached layers"
  fi
}

@test "bake supports the target pull attribute" {
  local basedir=${TEST_SCRATCH_DIR}/bake/pull-base
  local contextdir=${TEST_SCRATCH_DIR}/bake/pull
  mkdir -p "$basedir" "$contextdir"

  cat > "$basedir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=base
_EOF

  run_buildah build -t localhost/bake-pull-base:latest "$basedir"

  cat > "$contextdir/Containerfile" << _EOF
FROM localhost/bake-pull-base:latest
LABEL bake-test=pull
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "pull": false,
      "tags": ["localhost/bake-pull-false:latest"]
    }
  }
}
_EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah inspect --format '{{index .Docker.Config.Labels "bake-test"}}' localhost/bake-pull-false:latest
  expect_output "pull"

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "pull": true,
      "tags": ["localhost/bake-pull-true:latest"]
    }
  }
}
_EOF

  run_buildah 125 bake -f "$contextdir/docker-bake.json"
  expect_output --substring "localhost/bake-pull-base"
}

@test "bake inherits and overrides the target pull attribute" {
  local basedir=${TEST_SCRATCH_DIR}/bake/inherited-pull-base
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherited-pull
  mkdir -p "$basedir" "$contextdir"

  cat > "$basedir/Containerfile" << _EOF
FROM scratch
LABEL bake-test=base
_EOF

  run_buildah build -t localhost/bake-inherited-pull-base:latest "$basedir"

  cat > "$contextdir/Containerfile" << _EOF
FROM localhost/bake-inherited-pull-base:latest
LABEL bake-test=inherited-pull
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "base": {
      "pull": true
    },
    "inherits-pull": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "inherits": ["base"],
      "tags": ["localhost/bake-inherits-pull:latest"]
    },
    "overrides-pull": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "inherits": ["base"],
      "pull": false,
      "tags": ["localhost/bake-overrides-pull:latest"]
    }
  }
}
_EOF

  # The inherited pull:true should attempt to pull the locally available image.
  run_buildah 125 bake -f "$contextdir/docker-bake.json" inherits-pull
  expect_output --substring "localhost/bake-inherited-pull-base"

  # The child's explicit pull:false should override the inherited value.
  run_buildah bake -f "$contextdir/docker-bake.json" overrides-pull

  run_buildah inspect --format '{{index .Docker.Config.Labels "bake-test"}}' localhost/bake-overrides-pull:latest
  expect_output "inherited-pull"
}

@test "bake supports the target network attribute" {
  skip_if_chroot
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bake/network
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine
RUN true
EOF

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "network": "none",
      "tags": ["localhost/bake-network:latest"]
    }
  }
}
EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  run_buildah 0 inspect --type image localhost/bake-network:latest
}

@test "bake inherits and overrides the target network attribute" {
  skip_if_chroot
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bake/inherited-network
  local host_netns
  mkdir -p "$contextdir"

  host_netns=$(readlink /proc/self/ns/net)

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine AS check-host
ARG HOST_NETNS
RUN test "$(readlink /proc/self/ns/net)" = "$HOST_NETNS"

FROM alpine AS check-none
ARG HOST_NETNS
RUN test "$(readlink /proc/self/ns/net)" != "$HOST_NETNS"
EOF

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "base": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "args": {
        "HOST_NETNS": "$host_netns"
      },
      "network": "host"
    },
    "inherited-network": {
      "inherits": ["base"],
      "target": "check-host",
      "tags": ["localhost/bake-inherited-network:latest"]
    },
    "overridden-network": {
      "inherits": ["base"],
      "target": "check-none",
      "network": "none",
      "tags": ["localhost/bake-overridden-network:latest"]
    }
  }
}
EOF

  run_buildah bake -f "$contextdir/docker-bake.json" inherited-network
  run_buildah 0 inspect --type image localhost/bake-inherited-network:latest

  run_buildah bake -f "$contextdir/docker-bake.json" overridden-network
  run_buildah 0 inspect --type image localhost/bake-overridden-network:latest
}

@test "bake supports target ulimits" {
  _prefetch alpine

  local contextdir=${TEST_SCRATCH_DIR}/bake/ulimits
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM alpine
RUN grep -E 'Max cpu time|Max open files' /proc/self/limits > /tmp/limits
RUN grep -qE '^Max cpu time[[:space:]]+300[[:space:]]+300' /tmp/limits
RUN grep -qE '^Max open files[[:space:]]+1024[[:space:]]+1024' /tmp/limits
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "ulimits": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "ulimits": [
        "cpu=300",
        "nofile=1024:1024"
      ]
    }
  }
}
_EOF

  run_buildah bake --file "$contextdir/docker-bake.json" ulimits
}

@test "bake inherits and overrides target ulimits" {
  _prefetch alpine

  local contextdir=${TEST_SCRATCH_DIR}/bake/inherited-ulimits
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" << _EOF
FROM alpine AS inherited
RUN grep -qE '^Max cpu time[[:space:]]+300[[:space:]]+300' /proc/self/limits

FROM alpine AS overridden
RUN grep -qE '^Max cpu time[[:space:]]+600[[:space:]]+600' /proc/self/limits
_EOF

  cat > "$contextdir/docker-bake.json" << _EOF
{
  "target": {
    "base": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "ulimits": [
        "cpu=300"
      ]
    },
    "inherited": {
      "inherits": ["base"],
      "target": "inherited"
    },
    "overridden": {
      "inherits": ["base"],
      "target": "overridden",
      "ulimits": [
        "cpu=600"
      ]
    }
  }
}
_EOF

  run_buildah bake --file "$contextdir/docker-bake.json" inherited overridden
}

@test "bake lists variables with defaults and null values" {
    local contextdir=${TEST_SCRATCH_DIR}/bake/list-variables-defaults
    mkdir -p "$contextdir"

    cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "ZED": {
      "default": "last"
    },
    "EMPTY": {
      "type": "string",
      "default": "",
      "description": "empty value"
    },
    "FALSE": {
      "type": "bool",
      "default": false,
      "description": "boolean default"
    },
    "COUNT": {
      "type": "number",
      "default": 42,
      "description": "number default"
    },
    "NULL": {
      "type": "string",
      "default": null
    },
    "UNSET": {}
  }
}
EOF

    run_buildah bake --file "$contextdir/docker-bake.json" --list=variables

    assert "$output" =~ 'VARIABLE'
    assert "$output" =~ 'COUNT[[:space:]]+number[[:space:]]+42[[:space:]]+number default'
    assert "$output" =~ 'EMPTY[[:space:]]+string[[:space:]]+empty value'
    assert "$output" =~ 'FALSE[[:space:]]+bool[[:space:]]+false[[:space:]]+boolean default'
    assert "$output" =~ 'NULL[[:space:]]+string[[:space:]]+<null>'
    assert "$output" =~ 'UNSET[[:space:]]+<null>'
    assert "$output" =~ 'ZED[[:space:]]+last'

    mapfile -t names < <(tail -n +2 <<< "$output" | awk '{print $1}')
    [[ "${names[*]}" == "COUNT EMPTY FALSE NULL UNSET ZED" ]] ||
        die "variables were not listed alphabetically: ${names[*]}"
}

@test "bake list variables uses environment overrides" {
    local contextdir=${TEST_SCRATCH_DIR}/bake/list-variables-env
    mkdir -p "$contextdir"

    cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "STRING": {
      "type": "string",
      "default": "default"
    },
    "BOOL": {
      "type": "bool",
      "default": false
    },
    "NUMBER": {
      "type": "number",
      "default": 1
    },
    "UNSET": {}
  }
}
EOF

    STRING=from-env \
    BOOL=true \
    NUMBER=42 \
    UNSET=provided \
        run_buildah bake --file "$contextdir/docker-bake.json" --list=variables

    assert "$output" =~ 'STRING[[:space:]]+string[[:space:]]+from-env'
    assert "$output" =~ 'BOOL[[:space:]]+bool[[:space:]]+true'
    assert "$output" =~ 'NUMBER[[:space:]]+number[[:space:]]+42'
    assert "$output" =~ 'UNSET[[:space:]]+provided'
}

@test "bake list variables can disable environment lookup" {
    local contextdir=${TEST_SCRATCH_DIR}/bake/list-variables-no-env
    mkdir -p "$contextdir"

    cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "STRING": {
      "type": "string",
      "default": "default"
    },
    "UNSET": {}
  }
}
EOF

    STRING=from-env \
    UNSET=provided \
    BUILDX_BAKE_DISABLE_VARS_ENV_LOOKUP=1 \
        run_buildah bake --file "$contextdir/docker-bake.json" --list=variables

    assert "$output" =~ 'STRING[[:space:]]+string[[:space:]]+default'
    assert "$output" =~ 'UNSET[[:space:]]+<null>'
}

@test "bake list variables rejects invalid boolean environment overrides" {
    local contextdir=${TEST_SCRATCH_DIR}/bake/list-variables-invalid-bool
    mkdir -p "$contextdir"

    cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "BOOL": {
      "type": "bool",
      "default": false
    }
  }
}
EOF

    BOOL=not-a-bool run_buildah 125 bake --file "$contextdir/docker-bake.json" --list=variables

    assert "$output" =~ 'failed to parse BOOL as bool'
}


@test "bake allows --var to override defaults and environment variables" {
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bake/variable-cli-override
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine
ARG BAKE_VALUE
LABEL bake-test="$BAKE_VALUE"
EOF

  cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "BAKE_TEST_VALUE": {
      "default": "default"
    }
  },
  "target": {
    "default": {
      "context": ".",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "${BAKE_TEST_VALUE}"
      },
      "tags": ["localhost/bake-variable-cli-override:latest"]
    }
  }
}
EOF

  (
    cd "$contextdir"
    BAKE_TEST_VALUE=environment \
      run_buildah 0 bake -f docker-bake.json --var BAKE_TEST_VALUE=cli
  )

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-variable-cli-override:latest
  expect_output "cli"
}

@test "bake uses the last --var override and honours disabled environment lookup" {
  _prefetch alpine
  local contextdir=${TEST_SCRATCH_DIR}/bake/variable-cli-precedence
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM alpine
ARG BAKE_VALUE
LABEL bake-test="$BAKE_VALUE"
EOF

  cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "BAKE_TEST_VALUE": {
      "default": "default"
    }
  },
  "target": {
    "default": {
      "context": ".",
      "dockerfile": "Containerfile",
      "args": {
        "BAKE_VALUE": "${BAKE_TEST_VALUE}"
      },
      "tags": ["localhost/bake-variable-cli-precedence:latest"]
    }
  }
}
EOF

  (
    cd "$contextdir"
    BUILDX_BAKE_DISABLE_VARS_ENV_LOOKUP=1 \
    BAKE_TEST_VALUE=environment \
      run_buildah 0 bake -f docker-bake.json \
        --var BAKE_TEST_VALUE=first \
        --var BAKE_TEST_VALUE=last
  )

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-variable-cli-precedence:latest
  expect_output "last"
}

@test "bake rejects invalid CLI variable overrides" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/variable-cli-errors
  mkdir -p "$contextdir"

  cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "BAKE_TEST_VALUE": {
      "default": "default"
    },
    "BAKE_TEST_BOOL": {
      "type": "bool",
      "default": false
    },
    "BAKE_TEST_NUMBER": {
      "type": "number",
      "default": 1
    }
  },
  "target": {
    "default": {}
  }
}
EOF

  run_buildah 125 bake -f "$contextdir/docker-bake.json" \
    --var BAKE_TEST_VALUE
  assert "$output" =~ 'expected NAME=value'

  run_buildah 125 bake -f "$contextdir/docker-bake.json" \
    --var BAKE_TEST_UNKNOWN=value
  assert "$output" =~ 'unknown Bake variable "BAKE_TEST_UNKNOWN"'

  run_buildah 125 bake -f "$contextdir/docker-bake.json" \
    --var BAKE_TEST_BOOL=not-a-bool
  assert "$output" =~ 'failed to parse BAKE_TEST_BOOL as bool'

  run_buildah 125 bake -f "$contextdir/docker-bake.json" \
    --var BAKE_TEST_NUMBER=not-a-number
  assert "$output" =~ 'failed to parse BAKE_TEST_NUMBER as number'
}

@test "bake list variables uses CLI overrides" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/list-variables-cli
  mkdir -p "$contextdir"

  cat > "$contextdir/docker-bake.json" <<'EOF'
{
  "variable": {
    "STRING": {
      "type": "string",
      "default": "default"
    },
    "BOOL": {
      "type": "bool",
      "default": false
    },
    "NUMBER": {
      "type": "number",
      "default": 1
    }
  }
}
EOF

  STRING=from-env \
  BOOL=false \
  run_buildah 0 bake --file "$contextdir/docker-bake.json" \
    --list=variables \
    --var STRING=from-cli \
    --var BOOL=true \
    --var NUMBER=42

  assert "$output" =~ 'STRING[[:space:]]+string[[:space:]]+from-cli'
  assert "$output" =~ 'BOOL[[:space:]]+bool[[:space:]]+true'
  assert "$output" =~ 'NUMBER[[:space:]]+number[[:space:]]+42'
}

@test "bake builds from a remote Git context" {
  if ! which git ; then
    skip "no git in PATH"
  fi
  if ! start_git_daemon ${TEST_SOURCES}/git-daemon/repo-with-containerfile-on-old-commit.tar.gz ; then
    skip "error running git daemon"
  fi

  local contextdir=${TEST_SCRATCH_DIR}/bake/remote-context
  mkdir -p "$contextdir"

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "default": {
      "context": "git://localhost:${GITPORT}/repo#f94193d34548eb58650a10a5183936d32c2d3280",
      "tags": ["localhost/bake-remote-context:latest"]
    }
  }
}
EOF

  run_buildah 0 bake -f "$contextdir/docker-bake.json"
  expect_output --substring "ADD file.txt /file.txt"
  run_buildah 0 inspect --type image localhost/bake-remote-context:latest
}

@test "bake resolves a Dockerfile inside a remote tarball context" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/remote-tarball
  local contentdir=${TEST_SCRATCH_DIR}/bake/remote-tarball-content
  mkdir -p "$contextdir" "$contentdir/source/nested"

  cat > "$contentdir/source/nested/Dockerfile" <<'EOF'
FROM scratch
LABEL bake-test=remote-tarball
EOF

  tar -C "$contentdir/source" -czf "$contentdir/context.tar.gz" .
  starthttpd "$contentdir"

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "default": {
      "context": "http://127.0.0.1:${HTTP_SERVER_PORT}/context.tar.gz",
      "dockerfile": "nested/Dockerfile",
      "tags": ["localhost/bake-remote-tarball:latest"]
    }
  }
}
EOF

  run_buildah 0 bake -f "$contextdir/docker-bake.json"
  stophttpd

  run_buildah 0 inspect --type image --format \
    '{{ index .OCIv1.Config.Labels "bake-test" }}' \
    localhost/bake-remote-tarball:latest
  expect_output "remote-tarball"
}


@test "bake builds multiple platforms and applies all tags to the manifest" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/multiple-platforms
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM scratch
LABEL bake-test=multiple-platforms
EOF

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "platforms": ["linux/amd64", "linux/arm64"],
      "tags": [
        "localhost/bake-multi-platform:latest",
        "localhost/bake-multi-platform:stable"
      ]
    }
  }
}
EOF

  run_buildah bake -f "$contextdir/docker-bake.json"

  local manifest_content
  manifest_content=$(buildah manifest inspect localhost/bake-multi-platform:latest)
  run jq -r '[.manifests[].platform.architecture] | sort | join(",")' <<< "$manifest_content"
  expect_output "amd64,arm64"
  run jq -r '[.manifests[].digest] | sort | join(",")' <<< "$manifest_content"
  local manifest_digests="$output"

  manifest_content=$(buildah manifest inspect localhost/bake-multi-platform:stable)
  run jq -r '[.manifests[].platform.architecture] | sort | join(",")' <<< "$manifest_content"
  expect_output "amd64,arm64"
  run jq -r '[.manifests[].digest] | sort | join(",")' <<< "$manifest_content"
  assert "$output" = "$manifest_digests"
}

@test "bake builds multiple platforms with a single tag" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/multiple-platforms-single-tag
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM scratch
LABEL bake-test=multiple-platforms-single-tag
EOF

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "platforms": ["linux/amd64", "linux/arm64"],
      "tags": ["localhost/bake-multi-platform-single:latest"]
    }
  }
}
EOF

  run_buildah 0 bake -f "$contextdir/docker-bake.json"

  local manifest_content
  manifest_content=$(buildah manifest inspect localhost/bake-multi-platform-single:latest)

  run jq -r '[.manifests[].platform.architecture] | sort | join(",")' <<< "$manifest_content"
  expect_output "amd64,arm64"
}

@test "bake requires a tag when building multiple platforms" {
  local config=${TEST_SCRATCH_DIR}/bake/multiple-platforms-no-tags.json
  mkdir -p "$(dirname "$config")"

  cat > "$config" <<'EOF'
{
  "target": {
    "default": {
      "platforms": ["linux/amd64", "linux/arm64"]
    }
  }
}
EOF

  run_buildah 125 bake -f "$config"
  expect_output --substring 'at least one tag is required when building multiple platforms'
}

@test "bake honours the inherited registries configuration flag" {
  local contextdir=${TEST_SCRATCH_DIR}/bake/registries-conf
  local registries_conf=${contextdir}/registries.conf
  mkdir -p "$contextdir"

  cat > "$contextdir/Containerfile" <<'EOF'
FROM registry.invalid/bake-registries-conf:latest
EOF

  cat > "$contextdir/docker-bake.json" <<EOF
{
  "target": {
    "default": {
      "context": "$contextdir",
      "dockerfile": "Containerfile",
      "tags": ["localhost/bake-registries-conf:latest"]
    }
  }
}
EOF

  echo 'this is not valid TOML' > "$registries_conf"

  run_buildah 125 --registries-conf "$registries_conf" bake \
    -f "$contextdir/docker-bake.json"

  expect_output --substring "$registries_conf"
}
