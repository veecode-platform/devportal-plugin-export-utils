#!/usr/bin/env bash

errors=()
images=()
exported_plugins=()  # tracks "pluginPath:pluginName" for workspace bundling
plugin_publish_errors=()  # dual-publish (also-publish-plugins) per-plugin push failures; kept
                           # separate from errors so they never trip the anti-partial-bundle guard
IFS=$'\n'

workspaceOverlayFolder="$(dirname "${INPUTS_PLUGINS_FILE}")"
skipWorkspace=false

# INPUTS_IMAGE_TAG_SUFFIX (optional) is appended to every image tag, per plugin and workspace bundle, so that two
# publications of the same plugin version never share a tag. Empty keeps the previous tags.

# INPUTS_CLI_VERSION must be set; or fall back to old default INPUTS_JANUS_CLI_VERSION

INPUTS_CLI_PACKAGE=${INPUTS_CLI_PACKAGE:-"@red-hat-developer-hub/cli"} 
# set command names based on CLI package
EXPORT_COMMAND=("plugin" "export")
INPUTS_CONTAINER_BUILD_TOOL=${INPUTS_CONTAINER_BUILD_TOOL:-"podman"}
PACKAGE_COMMAND=("plugin" "package" "--container-tool" "${INPUTS_CONTAINER_BUILD_TOOL}")


##########################################################
# start TODO remove this once fully migrated to rhdh-cli
# fall back to old Janus defaults
if [[ "${INPUTS_JANUS_CLI_VERSION}" ]]
then
    INPUTS_CLI_VERSION="${INPUTS_JANUS_CLI_VERSION}"
fi
# fall back to old janus-idp/cli commands
if [[ "${INPUTS_CLI_PACKAGE}" == "@janus-idp/cli" ]]
then
    EXPORT_COMMAND=("package" "export-dynamic-plugin")
    PACKAGE_COMMAND=("package" "package-dynamic-plugins")
fi
# end TODO remove this once fully migrated to rhdh-cli
##########################################################

# by default, run online with npx --yes installing the cli
# use a local binary (for airgapped/hermetic use cases) with:
# export INPUTS_CLI_CALLER=/path/to/node_modules/.bin/rhdh-cli
#
# Pin floating transitive deps of the CLI: npx resolves the CLI's dependency RANGES
# fresh on every run, so pinning the CLI version alone does not give a reproducible
# toolchain. @backstage/config-loader@1.11.0 (2026-07-14, inside the CLI's ^1.10.9
# range) swapped the config-schema compiler to ts-json-schema-generator, which rejects
# config.d.ts files importing source-only paths (e.g. backstage-plugin-theme <=0.14.9)
# and broke previously-green exports. Installing the pin alongside the CLI makes npm
# dedupe the CLI's own dependency to the pinned version.
# schema-utils >=4.8.0 (2026-10-18) peers on webpack ^5.112.0, which makes npm add a
# second webpack next to the one the CLI pins. With two copies the Scalprum build stops
# without an error, the CLI exits 0, and frontend plugins ship an empty dist-scalprum.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USE_LOCKED_CLI=false
if [[ -z "${INPUTS_CLI_CALLER:-}" && "${INPUTS_CLI_PACKAGE}" == "@red-hat-developer-hub/cli" && -f "${SCRIPT_DIR}/cli-lock/${INPUTS_CLI_VERSION}/package-lock.json" ]]
then
    USE_LOCKED_CLI=true
elif [[ "${INPUTS_CLI_PACKAGE}" == "@red-hat-developer-hub/cli" ]]
then
    INPUTS_CLI_CALLER=${INPUTS_CLI_CALLER:-"npx --yes --package=@backstage/config-loader@1.10.12 --package=schema-utils@4.7.0 --package=${INPUTS_CLI_PACKAGE}@${INPUTS_CLI_VERSION} -- rhdh-cli"}
else
    INPUTS_CLI_CALLER=${INPUTS_CLI_CALLER:-"npx --yes ${INPUTS_CLI_PACKAGE}@${INPUTS_CLI_VERSION}"}
fi

# shellcheck source=export-dynamic/pack-dist-dynamic.sh
source "${SCRIPT_DIR}/pack-dist-dynamic.sh"
# shellcheck source=export-dynamic/validate-plugin-payload.sh
source "${SCRIPT_DIR}/validate-plugin-payload.sh"

# Install the CLI from a committed lockfile when there is one for its version: see cli-lock/README.md.
# The wrapper gives the CLI the PATH that npx gives: its own binaries first (a package without
# @backstage/cli uses them in its prepack), then the ones of the calling directory and its parents.
install_locked_cli() {
    local lock_dir="${SCRIPT_DIR}/cli-lock/${INPUTS_CLI_VERSION}" tool
    tool="$(mktemp -d "${TMPDIR:-/tmp}/rhdh-cli-XXXXXX")"
    cp "${lock_dir}/package.json" "${lock_dir}/package-lock.json" "${tool}/"
    echo "Installing ${INPUTS_CLI_PACKAGE}@${INPUTS_CLI_VERSION} from its lockfile"
    (cd "${tool}" && npm ci --no-audit --no-fund --loglevel=error) || return 1
    cat > "${tool}/rhdh-cli" <<EOF
#!/usr/bin/env bash
bins="${tool}/node_modules/.bin"
dir="\$PWD"
while [[ "\$dir" != "/" ]]; do bins="\$bins:\$dir/node_modules/.bin"; dir="\$(dirname "\$dir")"; done
PATH="\$bins:\$PATH" exec "${tool}/node_modules/.bin/rhdh-cli" "\$@"
EOF
    chmod +x "${tool}/rhdh-cli"
    INPUTS_CLI_CALLER="${tool}/rhdh-cli"
}

# Check local installation first, then fall back to npx --yes (requires network)
run_cli() {
    local cli_args=("$@")
    local cli_bin=()

    # split by spaces into an array so we can execute
    IFS=" " read -r -a cli_bin <<< "$INPUTS_CLI_CALLER"
    IFS=" " read -r -a cli_args_split <<< "${cli_args[@]}"

    # use @ not * to ignore newlines and show array values as a single line
    # shellcheck disable=SC2145
    echo "  > ${cli_bin[@]} ${cli_args_split[@]}"
    # fold the log on success (the CLI can exit 0 after a partial build); dump it in full on error
    # we WANT cli_args to split by spaces here
    # shellcheck disable=SC2068
    if ! "${cli_bin[@]}" ${cli_args_split[@]} >"${TMPDIR:-/tmp}/export-dynamic-cli.log" 2>&1; then
        echo "Error running CLI: "
		echo "##########################################################"
        cat "${TMPDIR:-/tmp}/export-dynamic-cli.log"
		echo "##########################################################"

        # Search for both types of log files for backwards compatibility
        local yarn_install_logs=("yarn-install.log" "rhdh-cli.yarn-install.log")
        for log_file in "${yarn_install_logs[@]}"; do
            if [[ -f "$log_file" ]]; then
                cat "$log_file"
                echo "##########################################################"
            fi
        done
        return 1
    fi
    echo "::group::CLI output"
    cat "${TMPDIR:-/tmp}/export-dynamic-cli.log"
    echo "::endgroup::"
    rm -f "${TMPDIR:-/tmp}/export-dynamic-cli.log"
    return 0
}

# Checks whether a tag already exists in the remote registry, without pulling the image.
# Used only by the dual-publish immutability guard in package_and_push_plugin below.
# Prefers skopeo when available on the runner, falling back to the configured container
# build tool's own remote-manifest inspection otherwise.
tag_exists_in_registry() {
    local ref="$1"
    if command -v skopeo >/dev/null 2>&1; then
        skopeo inspect --format '{{.Digest}}' "docker://${ref}" >/dev/null 2>&1
    else
        "${INPUTS_CONTAINER_BUILD_TOOL}" manifest inspect "${ref}" >/dev/null 2>&1
    fi
}

# Succeeds only when the locally built image carries a non-empty io.backstage.dynamic-packages
# annotation. The CLI exits 0 even when staging a plugin fails, and then annotates an empty
# list, so the exit code alone cannot tell a broken package from a good one.
dynamic_packages_annotation_ok() {
    local ref="$1"
    local plugin_name="$2"
    local annotation
    annotation="$("${INPUTS_CONTAINER_BUILD_TOOL}" image inspect --format '{{ index .Annotations "io.backstage.dynamic-packages" }}' "${ref}" 2>/dev/null)" || annotation=""
    if [[ -z "${annotation}" ]] || ! printf '%s' "${annotation}" | base64 -d 2>/dev/null | jq -e 'type == "array" and length > 0' >/dev/null 2>&1; then
        echo "::error title=Missing dynamic-packages annotation::${plugin_name}: ${ref} has no readable io.backstage.dynamic-packages annotation or an empty list"
        return 1
    fi
    return 0
}

# Packages the plugin exported into the current directory's ./dist-dynamic into a container
# image, and pushes it if INPUTS_PUSH_CONTAINER_IMAGE is true. On success, appends the image
# ref to the shared "images" array; on failure, appends $pluginPath to the array named by
# error_array_name (nameref), so callers can route failures to different error tracks.
#
# check_immutable="true" additionally skips the push (log-only) when the target tag already
# exists in the registry — used only by the dual-publish path (also-publish-plugins), whose
# per-plugin tags are expected to be immutable per-version. The pre-existing single-plugin
# (non-bundle) path passes check_immutable="false" to keep its current overwrite-on-republish
# behavior unchanged.
package_and_push_plugin() {
    local plugin_name="$1"
    local error_array_name="$2"
    local check_immutable="$3"
    local -n error_array_ref="$error_array_name"

    local plugin_version="${INPUTS_IMAGE_TAG_PREFIX}$(jq -r '.version' package.json)${INPUTS_IMAGE_TAG_SUFFIX:-}"
    local plugin_container_tag="${INPUTS_IMAGE_REPOSITORY_PREFIX}/${plugin_name}:${plugin_version}"

    if [[ "${check_immutable}" == "true" ]] && [[ "${INPUTS_PUSH_CONTAINER_IMAGE}" == "true" ]] && tag_exists_in_registry "${plugin_container_tag}"
    then
        echo "::notice title=Immutable tag exists::${plugin_container_tag} already exists in the registry, skipping push"
        return 0
    fi

    echo "========== Packaging Container ${plugin_container_tag} =========="
    if run_cli "${PACKAGE_COMMAND[@]}" --tag "${plugin_container_tag}"; then
        if ! dynamic_packages_annotation_ok "${plugin_container_tag}" "${plugin_name}"; then
            error_array_ref+=("${pluginPath}")
        elif ! assert_local_plugin_image "${plugin_container_tag}"; then
            echo " Error: packaged image has no installable payload for ${pluginPath}"
            error_array_ref+=("${pluginPath}")
        elif [[ "${INPUTS_PUSH_CONTAINER_IMAGE}" == "true" ]]
        then
            echo "========== Publishing Container ${plugin_container_tag} =========="
            if ${INPUTS_CONTAINER_BUILD_TOOL} push "$plugin_container_tag"; then
                images+=("${plugin_container_tag}")
            else
                echo " Error pushing container image"
                error_array_ref+=("${pluginPath}")
            fi
        else
            images+=("${plugin_container_tag}")
        fi
    else
        echo " Error building container image"
        error_array_ref+=("${pluginPath}")
    fi
}

if [[ "${USE_LOCKED_CLI}" == "true" ]]
then
    install_locked_cli || { echo "::error::could not install ${INPUTS_CLI_PACKAGE}@${INPUTS_CLI_VERSION} from its lockfile"; exit 1; }
fi

set -e
if [[ "${INPUTS_LAST_PUBLISH_COMMIT}" != "" ]]
then
    pushd "${workspaceOverlayFolder}"  > /dev/null
    workspaceLastCommit="$(git log -1 --format=%H .)"
    echo "Checking if workspace last commit (${workspaceLastCommit}) is an ancestor of the last published commit (${INPUTS_LAST_PUBLISH_COMMIT})"
    if git merge-base --is-ancestor "${workspaceLastCommit}" "${INPUTS_LAST_PUBLISH_COMMIT}"
    then
        skipWorkspace=true
    fi
    popd  > /dev/null
fi

if [[ "${skipWorkspace}" == "true" ]]
then
    echo "Skipping workspace since it didn't change since last published commit (${INPUTS_LAST_PUBLISH_COMMIT})"
else
    overlay_backstage_json="${workspaceOverlayFolder}/backstage.json"
    overlay_supported_version=""
    if [[ -f "$overlay_backstage_json" ]]; then
        overlay_supported_version=$(jq -r '.version' "$overlay_backstage_json")
        if [[ "$overlay_supported_version" == "null" ]]; then
            overlay_supported_version=""
        fi
    fi

    if [[ -n "${INPUTS_IMAGE_REPOSITORY_PREFIX}" ]]; then
        _require_skopeo
    fi

    # We use '|| [[ -n "$plugin" ]]' to catch the last line even if it lacks a newline.
    # m3: lê a lista pelo descritor 3; um comando do laço que lê a entrada padrão (podman em contêiner com -i)
    # consumia o resto da lista, e só o primeiro plugin do workspace era exportado.
    while IFS= read -r plugin <&3 || [[ -n "$plugin" ]]
    do
        # echo "Processing plugin: $plugin"
        # Skip empty lines
        if [[ -z "${plugin// /}" ]]; then
            echo "Skip empty line"
            continue
        fi
        # Skip commented lines
        # shellcheck disable=SC2001
        if [[ "$(echo "$plugin" | sed 's/^#.*//')" == "" ]]; then
            echo "Skip commented line"
            continue
        fi
        # shellcheck disable=SC2001
        pluginPath=$(echo "$plugin" | sed 's/^\(^[^:]*\): *\(.*\)$/\1/')
        # shellcheck disable=SC2001
        args=$(echo "$plugin" | sed 's/^\(^[^:]*\): *\(.*\)$/\2/')
        
        # check if folder exists; if not, skip this package
        if [ ! -d "$pluginPath" ]; then
            echo "Skip missing package folder $pluginPath"
            continue
        fi
        pushd "$pluginPath" > /dev/null
        
        if [[ "$(grep -e '"role" *: *"frontend-plugin' package.json)" != "" ]]
        then
            pluginType=frontend
            optionalScalprumConfigFile="${workspaceOverlayFolder}/${pluginPath}/${INPUTS_SCALPRUM_CONFIG_FILE_NAME}"
            if [ -f "${optionalScalprumConfigFile}" ]
            then
                args="$args --scalprum-config ${optionalScalprumConfigFile}"
            fi
        else
            pluginType=backend
        fi
        
        echo "========== Exporting $pluginType plugin $pluginPath =========="
        
        optionalSourceOverlay="${workspaceOverlayFolder}/${pluginPath}/${INPUTS_SOURCE_OVERLAY_FOLDER_NAME}"
        if [ -d "${optionalSourceOverlay}" ]
        then
            echo "  copying source overlay"
            cp -Rfv "${optionalSourceOverlay}"/* .
        fi

        set +e
        if ! run_cli "${EXPORT_COMMAND[@]}" "$args"; then
            errors+=("${pluginPath}")
            set -e
            popd > /dev/null
            continue
        fi

        if [[ -n "$overlay_supported_version" ]] && [[ -f "dist-dynamic/package.json" ]]; then
            echo "  Setting supported-versions to ${overlay_supported_version} from overlay backstage.json"
            jq --arg ver "$overlay_supported_version" \
               '.backstage["supported-versions"] = $ver' \
               dist-dynamic/package.json > dist-dynamic/package.json.tmp \
               && mv dist-dynamic/package.json.tmp dist-dynamic/package.json
        fi

        if [[ "${pluginType}" == "frontend" ]] && [[ "${INPUTS_CLI_PACKAGE}" == "@red-hat-developer-hub/cli" ]] \
            && [[ "$args" != *"--no-generate-scalprum-assets"* ]] && [[ ! -f "dist-dynamic/dist-scalprum/plugin-manifest.json" ]] \
            && [[ ! -f "dist-dynamic/dist/mf-manifest.json" ]]
        then
            # m3: a CLI 2.x gera só o module federation padrão (dist/mf-manifest.json), que a RHDH 2.1 carrega (m1, achado 1)
            echo "::error title=Missing Scalprum assets::${pluginPath}: the CLI exited 0 but neither dist-dynamic/dist-scalprum/plugin-manifest.json nor dist-dynamic/dist/mf-manifest.json was generated"
            errors+=("${pluginPath}")
            set -e
            popd > /dev/null
            continue
        fi

        # Validate backstage.features for frontend plugins (NFS readiness)
        if [[ "$pluginType" == "frontend" ]] && [[ -f "dist-dynamic/package.json" ]]; then
            features=$(jq -c '.backstage.features // {}' dist-dynamic/package.json 2>/dev/null || echo '{}')
            if [[ "$features" == "{}" || "$features" == "null" || -z "$features" ]]; then
                echo "  ⚠️  backstage.features is missing or empty — plugin may not be NFS-ready"
            else
                echo "  ✅ backstage.features: $features"
            fi
        fi

        if ! assert_dist_dynamic_payload "$(pwd)/dist-dynamic"; then
            echo " Error: empty or incomplete dist-dynamic export for ${pluginPath}"
            errors+=("${pluginPath}")
            set -e
            popd > /dev/null
            continue
        fi
        echo

        if [[ "${INPUTS_IMAGE_REPOSITORY_PREFIX}" != "" ]]
        then
            PLUGIN_NAME=$(jq -r '.name | sub("^@"; "") | sub("[/@]"; "-")' package.json)

            if [[ "${INPUTS_BUNDLE_WORKSPACE}" == "true" ]]
            then
                # workspace bundling: just track the plugin for post-loop Containerfile build
                exported_plugins+=("${pluginPath}:${PLUGIN_NAME}")
                echo "  Queued for workspace bundle: ${PLUGIN_NAME}"

                # Dual publish (packaging-convergence plan, phase 1): additionally package+push
                # a per-plugin image alongside the workspace bundle. Inert unless
                # also-publish-plugins is explicitly enabled. Failures land in
                # plugin_publish_errors, never in errors, so they can't trip the
                # anti-partial-bundle guard below — see the plugin_publish_errors reporting
                # after the loop for why this is a deliberate non-fatal design choice.
                if [[ "${INPUTS_ALSO_PUBLISH_PLUGINS}" == "true" ]]
                then
                    package_and_push_plugin "${PLUGIN_NAME}" "plugin_publish_errors" "true"
                fi
            else
                package_and_push_plugin "${PLUGIN_NAME}" "errors" "false"
            fi
        fi
        echo

        if [[ "${INPUTS_DESTINATION}" != "" ]]
        then
            echo "========== Moving $pluginType plugin $pluginPath archive into ${INPUTS_DESTINATION} =========="

            packDestination=${INPUTS_DESTINATION}
            mkdir -pv "${packDestination}"

            echo "  running npm pack on a hardlink-free copy of './dist-dynamic'"
            if ! json=$(pack_dist_dynamic "$(pwd)/dist-dynamic" "$packDestination"); then
                errors+=("${pluginPath}")
                set -e
                popd > /dev/null
                continue
            fi
            set -e
            
            filename=$(echo "$json" | jq -r '.[0].filename')
            integrity=$(echo "$json" | jq -r '.[0].integrity')
            echo "$integrity" > "$packDestination/${filename}.integrity"
            optionalConfigFile="${workspaceOverlayFolder}/${pluginPath}/${INPUTS_APP_CONFIG_FILE_NAME}"
            if [ -f "${optionalConfigFile}" ]
            then
                echo "  copying default app-config"
                cp -v "${optionalConfigFile}" "$packDestination/${filename}.${INPUTS_APP_CONFIG_FILE_NAME}"
            fi
        fi
        set -e
        popd > /dev/null
    done 3< "${INPUTS_PLUGINS_FILE}"

    # Never publish a PARTIAL workspace bundle: the bundle tag represents the whole
    # plugins-list, and pushing it with plugins missing silently overwrites the last
    # complete bundle in the registry (this degraded live bundles on 2026-07-17).
    if [[ "${INPUTS_BUNDLE_WORKSPACE}" == "true" ]] && [[ ${#errors[@]} -gt 0 ]] && [[ ${#exported_plugins[@]} -gt 0 ]]
    then
        echo "========== Skipping workspace bundle: ${#errors[@]} plugin export(s) failed — refusing to overwrite the last complete bundle with a partial one =========="
    fi
    # Build workspace bundle image (all exported plugins in a single OCI image with 1 layer)
    if [[ "${INPUTS_BUNDLE_WORKSPACE}" == "true" ]] && [[ "${INPUTS_IMAGE_REPOSITORY_PREFIX}" != "" ]] && [[ ${#exported_plugins[@]} -gt 0 ]] && [[ ${#errors[@]} -eq 0 ]]
    then
        WORKSPACE_NAME=$(basename "${workspaceOverlayFolder}")
        # Strip trailing __ from tag prefix to get workspace-level tag (no per-plugin version)
        WORKSPACE_TAG="${INPUTS_IMAGE_TAG_PREFIX%__}"
        if [[ -z "${WORKSPACE_TAG}" ]]; then
            WORKSPACE_TAG="latest"
        fi
        WORKSPACE_TAG="${WORKSPACE_TAG}${INPUTS_IMAGE_TAG_SUFFIX:-}"
        WORKSPACE_IMAGE="${INPUTS_IMAGE_REPOSITORY_PREFIX}/${WORKSPACE_NAME}:${WORKSPACE_TAG}"

        # Generate multi-stage Containerfile: staging collects all dist-dynamic dirs,
        # final FROM scratch + single COPY produces exactly 1 layer (required by skopeo extraction)
        CONTAINERFILE=$(mktemp /tmp/Containerfile.XXXXXX)
        {
            echo "FROM scratch AS staging"
            for entry in "${exported_plugins[@]}"; do
                entryPath="${entry%%:*}"
                entryName="${entry##*:}"
                echo "COPY ${entryPath}/dist-dynamic /staging/${entryName}/"
            done
            echo "FROM scratch"
            echo "COPY --from=staging /staging/ /"
        } > "$CONTAINERFILE"

        echo "========== Building Workspace Bundle ${WORKSPACE_IMAGE} (${#exported_plugins[@]} plugins) =========="
        cat "$CONTAINERFILE"
        echo ""

        # Temporarily remove .dockerignore/.containerignore to prevent filtering of COPY sources
        # (some upstream workspaces exclude 'plugins/' which contains our dist-dynamic dirs)
        for ign in .dockerignore .containerignore; do
            if [ -f "$ign" ]; then mv "$ign" "${ign}.bundle-bak"; fi
        done

        if ${INPUTS_CONTAINER_BUILD_TOOL} build -f "$CONTAINERFILE" -t "${WORKSPACE_IMAGE}" .; then
            if [[ "${INPUTS_PUSH_CONTAINER_IMAGE}" == "true" ]]
            then
                echo "========== Publishing Workspace Bundle ${WORKSPACE_IMAGE} =========="
                if ${INPUTS_CONTAINER_BUILD_TOOL} push "${WORKSPACE_IMAGE}"; then
                    images+=("${WORKSPACE_IMAGE}")
                else
                    echo " Error pushing workspace bundle image"
                    errors+=("workspace-bundle:${WORKSPACE_NAME}")
                fi
            else
                images+=("${WORKSPACE_IMAGE}")
            fi
        else
            echo " Error building workspace bundle image"
            errors+=("workspace-bundle:${WORKSPACE_NAME}")
        fi

        # Restore ignore files
        for ign in .dockerignore .containerignore; do
            if [ -f "${ign}.bundle-bak" ]; then mv "${ign}.bundle-bak" "$ign"; fi
        done

        rm -f "$CONTAINERFILE"
    fi

    if [[ ${#errors[@]} -gt 0 ]]; then
        echo "Plugins with failed exports: ${errors[*]}"
    fi

    # Report dual-publish (also-publish-plugins) per-plugin push failures. Design decision:
    # this mode is additive/experimental, layered on top of an already-succeeding workspace
    # bundle publish, so a failure here must not fail the job or feed into the "errors" array
    # (which drives both the anti-partial-bundle guard above and the job's exit code below).
    # We only report loudly and move on.
    if [[ ${#plugin_publish_errors[@]} -gt 0 ]]; then
        echo "::warning title=Dual-publish per-plugin push failures::${#plugin_publish_errors[@]} plugin image(s) failed to package/push (also-publish-plugins): ${plugin_publish_errors[*]}"
        for pluginPublishError in "${plugin_publish_errors[@]}"; do
            echo "::error title=Dual-publish push failure::Failed to package/push per-plugin image for ${pluginPublishError}"
        done
    fi
fi

FAILED_EXPORTS_OUTPUT=${FAILED_EXPORTS_OUTPUT:-"failed-exports-output"}
touch "$FAILED_EXPORTS_OUTPUT"
for error in "${errors[@]}"
do
    echo "$error" >> "$FAILED_EXPORTS_OUTPUT"
done

PUBLISHED_EXPORTS_OUTPUT=${PUBLISHED_EXPORTS_OUTPUT:-"published-exports-output"}
touch "$PUBLISHED_EXPORTS_OUTPUT"
for image in "${images[@]}"
do
    echo "$image" >> "$PUBLISHED_EXPORTS_OUTPUT"
done

# write to a temp file if the GITHUB_OUTPUT pipe isn't set
if [[ ! "$GITHUB_OUTPUT" ]]; then GITHUB_OUTPUT=/tmp/github_output.txt; fi

echo "FAILED_EXPORTS<<EOF" | tee -a "$GITHUB_OUTPUT"
tee -a "$GITHUB_OUTPUT" < "$FAILED_EXPORTS_OUTPUT"
echo "EOF" | tee -a "$GITHUB_OUTPUT"

echo "PUBLISHED_EXPORTS<<EOF" | tee -a "$GITHUB_OUTPUT"
tee -a "$GITHUB_OUTPUT" < "$PUBLISHED_EXPORTS_OUTPUT"
echo "EOF" | tee -a "$GITHUB_OUTPUT"

if [[ "${skipWorkspace}" == "true" ]]
then
    echo "WORKSPACE_SKIPPED_UNCHANGED_SINCE=${INPUTS_LAST_PUBLISH_COMMIT}" | tee -a "$GITHUB_OUTPUT"
else
    echo "WORKSPACE_SKIPPED_UNCHANGED_SINCE=false" | tee -a "$GITHUB_OUTPUT"
fi

# exit a return code equivalent to the number of errors
exit $((${#errors[@]}))
