require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'shellwords'
require 'tmpdir'
require 'yaml'

class CiInfrastructureTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  APPS = %w[topolvm kubevirt cdi tekton kubevirt-tekton-tasks arc].freeze

  def manifest(path)
    YAML.load_file(File.join(ROOT, path))
  end

  def test_only_ci_platform_applications_are_declared
    applications = Dir[File.join(ROOT, 'scripts/resources/in-cluster/*.yaml')].map do |path|
      YAML.load_file(path)
    end
    assert_equal (APPS + ['kubean']).sort, applications.map { |app| app.dig('metadata', 'name') }.sort
    applications.reject { |app| app.dig('metadata', 'name') == 'kubean' }.each do |app|
      assert_equal 'infra-lab', app.dig('spec', 'destination', 'name')
      assert_equal true, app.dig('spec', 'syncPolicy', 'automated', 'selfHeal')
    end
    arc = applications.find { |app| app.dig('metadata', 'name') == 'arc' }
    assert_includes arc.dig('spec', 'syncPolicy', 'syncOptions'), 'ServerSideApply=true'
    parent = manifest('scripts/resources/bootstrap.yaml')
    assert_equal 'scripts/resources/in-cluster', parent.dig('spec', 'source', 'path')
  end

  def test_tekton_config_supplies_v082_required_fields_without_changing_pruning
    patch = YAML.safe_load(manifest('scripts/resources/ci/tekton/kustomization.yaml').dig('patches', 0, 'patch'))
    spec = patch.fetch('spec')
    assert_equal false, spec.dig('pruner', 'disabled')
    assert_equal true, spec.dig('tektonpruner', 'disabled')
    assert_equal({}, spec.dig('tektonpruner', 'global-config'))
    assert_equal({
      'config.yaml' => {},
      'disabled' => true,
      'multi-cluster-disabled' => true,
      'multi-cluster-role' => 'Hub'
    }, spec.fetch('scheduler'))
    assert_equal '1', patch.dig('metadata', 'annotations', 'argocd.argoproj.io/sync-wave')
  end

  def test_kubevirt_smoke_asserts_running_phase_instead_of_exact_conditions_array
    assertion = YAML.load_stream(File.read(File.join(ROOT, 'ci/kuttl/tests/kubevirt/00-assert.yaml'))).last
    assert_equal 'Running', assertion.dig('status', 'phase')
    refute assertion.dig('status').key?('conditions')
  end

  def test_installer_retries_and_installs_unzip_before_helm
    Dir.mktmpdir do |directory|
      bin = File.join(directory, 'bin')
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, 'curl'), <<~BASH)
        #!/bin/bash
        while (($#)); do
          if [[ $1 == -o ]]; then
            package_script=$2
            break
          fi
          shift
        done
        cat > "$package_script" <<'SCRIPT'
        [[ -f ${APT_CONFIG:?} ]]
        grep -q 'Acquire::ForceIPv4 "true"' "$APT_CONFIG"
        grep -q 'Acquire::Retries "5"' "$APT_CONFIG"
        printf '%s %s\\n' "$PKG" "${PKG_COMMANDS_LIST:-}" >> "${PACKAGE_INSTALLS_FILE:?}"
        if [[ $PKG == unzip ]]; then
          attempt_file=${INSTALL_ATTEMPT_FILE:?}
          attempt=$(($(cat "$attempt_file" 2>/dev/null || echo 0) + 1))
          printf '%s' "$attempt" > "$attempt_file"
          [[ $attempt -gt 1 ]] || exit 1
          touch "${UNZIP_INSTALLED_FILE:?}"
        else
          [[ $PKG == docker && ${PKG_COMMANDS_LIST:-} == kind,kubectl,helm ]]
          [[ -f ${UNZIP_INSTALLED_FILE:?} ]]
        fi
        SCRIPT
      BASH
      File.write(File.join(bin, 'argocd'), "#!/bin/sh\nexit 0\n")
      File.write(File.join(bin, 'sleep'), "#!/bin/sh\nexit 0\n")
      FileUtils.chmod(0o755, Dir[File.join(bin, '*')])

      attempts = File.join(directory, 'attempts')
      installs = File.join(directory, 'installs')
      unzip_installed = File.join(directory, 'unzip-installed')
      output, errors, result = Open3.capture3(
        { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}", 'INSTALL_ATTEMPT_FILE' => attempts,
          'PACKAGE_INSTALLS_FILE' => installs, 'UNZIP_INSTALLED_FILE' => unzip_installed },
        'bash', File.join(ROOT, 'scripts/install.sh')
      )

      assert result.success?, errors
      assert_equal '2', File.read(attempts)
      assert_equal ["unzip \n", "unzip \n", "docker kind,kubectl,helm\n"], File.readlines(installs)
      assert_includes errors, 'Package installation attempt 1/3 failed; retrying'
    end
  end

  def test_upgrade_validation_keeps_base_revision_and_prepares_its_harness
    steps = YAML.load_file(File.join(ROOT, '.github/workflows/on-demand.yml')).dig('jobs', 'validate', 'steps')
    checkout = steps.find { |step| step['uses']&.start_with?('actions/checkout@') }
    assert_includes checkout.dig('with', 'ref'), 'pull_request.base.sha'

    prepare = steps.find { |step| step['name'] == 'Prepare upgrade harness compatibility' }
    assert_equal "matrix.scenario == 'upgrade'", prepare['if']
    assert_includes prepare.dig('env', 'PR_NUMBER'), 'pull_request.number'
    assert_includes prepare['run'], 'git fetch --no-tags origin "$PR_HEAD_SHA"'
    assert_operator prepare['run'].index('git fetch'), :<, prepare['run'].index('git show "${PR_HEAD_SHA}:scripts/install.sh"')
    assert_includes prepare['run'], 'git show "${PR_HEAD_SHA}:scripts/_utils.sh" > scripts/_utils.sh'
    assert_includes prepare['run'], 'git show "${PR_HEAD_SHA}:scripts/install.sh" > scripts/install.sh'
    assert_includes prepare['run'], 'mkdir -p scripts/resources/overcloud'
    bootstrap = steps.index { |step| step['name'] == 'Provision nested AIO VM' }
    assert_operator steps.index(prepare), :<, bootstrap

    diagnostics = steps.find { |step| step['name'] == 'Report cluster diagnostics' }
    assert_includes diagnostics['run'], '-n kubean-system get jobs,pods -o wide'
    assert_includes diagnostics['run'], '-n kubean-system get events'
    assert_includes diagnostics['run'], 'argocd-application-controller'

    vm_status = steps.find { |step| step['name'] == 'Report AIO VM status' }
    assert_includes vm_status['run'], 'vagrant box list'
    guest_logs = steps.find { |step| step['name'] == 'Report AIO guest logs' }
    %w[lsblk pvs vgs lvs].each { |command| assert_includes guest_logs['run'], "sudo #{command}" }

    cleanup = steps.find { |step| step['name'] == 'Clean up lab resources' }
    assert_includes cleanup['run'], 'command -v kind'
    assert_includes cleanup['run'], 'sudo -n "$kind_bin" delete cluster --name in-cluster'
    assert_includes cleanup['run'], 'No AIO VM state found; skipping Vagrant destroy'
  end

  def test_upgrade_preparation_fetches_missing_pr_head_from_pull_ref
    git_path = ENV.fetch('PATH').split(File::PATH_SEPARATOR).map { |path| File.join(path, 'git') }
      .find { |path| File.file?(path) && File.executable?(path) }
    refute_nil git_path

    Dir.mktmpdir do |directory|
      remote = File.join(directory, 'remote.git')
      source = File.join(directory, 'source')
      checkout = File.join(directory, 'checkout')
      bin = File.join(directory, 'bin')
      FileUtils.mkdir_p([source, checkout, bin])

      run_git = lambda do |path, *args|
        output, errors, result = Open3.capture3(git_path, *args, chdir: path)
        assert result.success?, "#{args.join(' ')} failed: #{errors}"
        output.strip
      end

      run_git.call(directory, 'init', '--bare', remote)
      run_git.call(source, 'init')
      run_git.call(source, 'config', 'user.name', 'CI test')
      run_git.call(source, 'config', 'user.email', 'ci@example.invalid')
      run_git.call(source, 'config', 'commit.gpgsign', 'false')
      FileUtils.mkdir_p(File.join(source, 'scripts'))
      File.write(File.join(source, 'scripts/base.txt'), "base\n")
      run_git.call(source, 'add', '.')
      run_git.call(source, 'commit', '-m', 'base')
      run_git.call(source, 'remote', 'add', 'origin', remote)
      run_git.call(source, 'push', 'origin', 'HEAD:refs/heads/base')
      File.write(File.join(source, 'scripts/_utils.sh'), "PR compatibility utils\n")
      File.write(File.join(source, 'scripts/install.sh'), "PR installer\n")
      run_git.call(source, 'add', '.')
      run_git.call(source, 'commit', '-m', 'PR head')
      pr_head = run_git.call(source, 'rev-parse', 'HEAD')
      run_git.call(source, 'push', 'origin', 'HEAD:refs/heads/pr-head')
      run_git.call(directory, '--git-dir', remote, 'update-ref', 'refs/pull/42/head', pr_head)

      run_git.call(checkout, 'init')
      run_git.call(checkout, 'remote', 'add', 'origin', remote)
      run_git.call(checkout, 'fetch', '--depth=1', 'origin', 'refs/heads/base')
      run_git.call(checkout, 'checkout', '--detach', 'FETCH_HEAD')

      wrapper = File.join(bin, 'git')
      File.write(wrapper, <<~BASH)
        #!/bin/bash
        printf '%s\\n' "$*" >> "${GIT_COMMAND_LOG:?}"
        if [[ "$1" == fetch && "$*" == *"${PR_HEAD_SHA:?}"* && "$*" != *refs/pull/* ]]; then
          echo 'Simulated direct-SHA fetch failure' >&2
          exit 1
        fi
        exec #{Shellwords.escape(git_path)} "$@"
      BASH
      FileUtils.chmod(0o755, wrapper)

      workflow_steps = manifest('.github/workflows/on-demand.yml').dig('jobs', 'validate', 'steps')
      prepare = workflow_steps.find { |step| step['name'] == 'Prepare upgrade harness compatibility' }
      command_log = File.join(directory, 'git-commands')
      output, errors, result = Open3.capture3(
        { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}", 'PR_HEAD_SHA' => pr_head,
          'PR_NUMBER' => '42', 'GIT_COMMAND_LOG' => command_log },
        'bash', '-e', '-c', prepare.fetch('run'), chdir: checkout
      )

      assert result.success?, errors
      assert_includes output, 'Direct fetch failed; trying refs/pull/42/head'
      assert_includes output, "Using PR head commit #{pr_head}"
      assert_equal "PR compatibility utils\n", File.read(File.join(checkout, 'scripts/_utils.sh'))
      assert_equal "PR installer\n", File.read(File.join(checkout, 'scripts/install.sh'))
      assert File.directory?(File.join(checkout, 'scripts/resources/overcloud'))
      assert_includes File.read(command_log), "fetch --no-tags origin refs/pull/42/head"
    end
  end

  def test_argo_app_diagnostics_include_failed_pod_logs
    script = <<~BASH
      export __name__=ci_check DEBUG=false
      source ./configure.sh
      function argocd { :; }
      function kubectl {
        printf 'kubectl %s\\n' "$*" >&2
        case "$*" in
          *"get application topolvm -n argocd -o jsonpath={.spec.destination.namespace}"*)
            printf 'topolvm-system\\n'
            ;;
          *"get application topolvm -n argocd -o jsonpath={.spec.destination.name}"*)
            printf 'infra-lab\\n'
            ;;
          *"--kubeconfig /tmp/kubeconfig.yml get pods -n topolvm-system --no-headers"*)
            printf 'topolvm-lvmd-0 0/1 CrashLoopBackOff 3 2m\\n'
            ;;
        esac
      }
      _dump_argo_app_diagnostics topolvm
    BASH
    output, errors, result = Open3.capture3('bash', '-c', script, chdir: File.join(ROOT, 'scripts'))
    assert result.success?, errors
    assert_includes output, 'Collecting topolvm workload resources from the infra-lab cluster'
    assert_includes errors, '--kubeconfig /tmp/kubeconfig.yml describe pod/topolvm-lvmd-0 -n topolvm-system'
    assert_includes errors, '--kubeconfig /tmp/kubeconfig.yml logs pod/topolvm-lvmd-0 -n topolvm-system --all-containers=true --tail=100 --timestamps'
    assert_includes errors, '--kubeconfig /tmp/kubeconfig.yml logs pod/topolvm-lvmd-0 -n topolvm-system --all-containers=true --previous --tail=100 --timestamps'
  end

  def test_kuttl_failure_dumps_current_and_previous_logs_for_unhealthy_pods
    Dir.mktmpdir do |directory|
      bin = File.join(directory, 'bin')
      FileUtils.mkdir_p(bin)
      kubectl = File.join(bin, 'kubectl')
      File.write(kubectl, <<~BASH)
        #!/bin/bash
        printf '%s\\n' "$*" >> "${KUBECTL_CALLS:?}"
        if [[ "$1" == kuttl ]]; then exit 1; fi
        if [[ "$1" == get && "$2" == pods && "$*" == *--no-headers* ]]; then
          printf 'topolvm-system topolvm-lvmd-0 0/1 CrashLoopBackOff 3 2m\\n'
        fi
        if [[ "$1" == logs ]]; then printf 'container log output\\n'; fi
      BASH
      FileUtils.chmod(0o755, kubectl)
      calls = File.join(directory, 'kubectl-calls')
      output, errors, result = Open3.capture3(
        { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}", 'INFRA_COMPONENTS' => 'topolvm',
          'KUBECTL_CALLS' => calls },
        'bash', File.join(ROOT, 'ci/validate_components.sh')
      )

      assert_equal 1, result.exitstatus
      assert_includes output, 'container log output'
      kubectl_calls = File.read(calls)
      assert_includes kubectl_calls, 'logs -n topolvm-system topolvm-lvmd-0 --all-containers=true --tail=100 --timestamps'
      assert_includes kubectl_calls, 'logs -n topolvm-system topolvm-lvmd-0 --all-containers=true --previous --tail=100 --timestamps'
      assert_includes errors, 'Cluster state after topolvm KUTTL failure'
    end
  end

  def test_inventory_contains_each_nodes_roles
    Dir.mktmpdir do |directory|
      FileUtils.mkdir_p(File.join(directory, 'scripts/resources/overcloud'))
      FileUtils.cp_r(File.join(ROOT, 'config'), directory)
      FileUtils.cp(File.join(ROOT, 'distros_supported.yml'), directory)
      source = File.read(File.join(ROOT, 'Vagrantfile')).split("unless File.exist?", 2).first
      Object.new.instance_eval(source, File.join(directory, 'Vagrantfile'))
      configmap = YAML.load_file(File.join(directory, 'scripts/resources/overcloud/hosts.yaml'))
      inventory = YAML.safe_load(configmap.dig('data', 'hosts.yml'))
      nodes = manifest('config/default.yml')
      assert_equal nodes.map { |node| node['name'] }.sort, inventory.dig('all', 'hosts').keys.sort
      %w[kube_control_plane kube_node etcd].each do |role|
        expected = nodes.select { |node| node['roles'].include?(role) }.map { |node| node['name'] }
        assert_equal expected.sort, inventory.dig('all', 'children', role, 'hosts').keys.sort
      end
    end
  end

  def test_workers_supply_topolvm_storage_without_lab_hardware
    values = manifest('scripts/resources/in-cluster/topolvm.yaml').dig('spec', 'source', 'helm', 'valuesObject')
    volume_group = values.dig('lvmd', 'deviceClasses', 0, 'volume-group')
    manifest('config/default.yml').each do |node|
      assert_empty node.keys & %w[pmem qat_dev sriov_dev sriov_numvfs numa_nodes]
      next unless node['roles'].include?('kube_node')

      assert node.fetch('volumes').any? { |volume| volume['volume_group'] == volume_group }
    end
    storage = values.dig('storageClasses', 0, 'storageClass')
    assert_equal 'WaitForFirstConsumer', storage['volumeBindingMode']
    assert_equal true, storage['allowVolumeExpansion']
    kubevirt = manifest('scripts/resources/in-cluster/kubevirt.yaml').dig('spec', 'source', 'helm', 'valuesObject', 'kubevirt', 'configuration')
    assert_includes kubevirt.dig('developerConfiguration', 'featureGates'), 'EnableVirtioFsConfigVolumes'
    assert_equal true, kubevirt.dig('network', 'permitBridgeInterfaceOnPodNetwork')
  end

  def test_kuttl_cases_cover_each_component
    test_cases = Dir[File.join(ROOT, 'ci/kuttl/tests/*')].to_h do |directory|
      component = File.basename(directory)
      test_case = YAML.load_file(File.join(directory, '00-test-case.yaml'))
      assert_equal component, test_case.dig('testRunSelector', 'matchLabels', 'component')
      assert File.file?(File.join(directory, '00-assert.yaml'))
      [component, test_case]
    end
    assert_equal APPS.sort, test_cases.keys.sort
  end

  def test_kuttl_smoke_resources_and_timeouts
    resources = YAML.load_stream(File.read(File.join(ROOT, 'ci/kuttl/tests/topolvm/00-smoke.yaml')))
    assert_equal %w[PersistentVolumeClaim Pod], resources.map { |resource| resource['kind'] }
    assert_equal 'storage-smoke', resources.last.dig('spec', 'volumes', 0, 'persistentVolumeClaim', 'claimName')
    assert_equal 'Never', resources.last.dig('spec', 'restartPolicy')
    assert_includes resources.last.dig('spec', 'containers', 0, 'command').last, 'test "$(cat /data/check)" = infra-lab'
    %w[00 01].each do |step|
      documents = YAML.load_stream(File.read(File.join(ROOT, "ci/kuttl/tests/topolvm/#{step}-assert.yaml")))
      assert_equal 300, documents.first['timeout']
      assert_equal(step == '00' ? 'Bound' : 'Succeeded', documents.last.dig('status', 'phase'))
    end
  end

  def test_kuttl_arc_checks_every_rollout_and_propagates_failures
    command = manifest('ci/kuttl/tests/arc/00-smoke.yaml').fetch('commands').first
    assert_equal(-1, command['timeout'])
    assertion = YAML.load_stream(File.read(File.join(ROOT, 'ci/kuttl/tests/arc/00-assert.yaml'))).last
    assert_equal 1, assertion.dig('status', 'availableReplicas')
    refute assertion.dig('status').key?('conditions')
    %w[success empty list-failure rollout-failure].each do |scenario|
      script = <<~BASH
        function kubectl {
          if [[ "$*" == "-n arc-system get deployments -o name" ]]; then
            case "#{scenario}" in
              empty) return 0 ;;
              list-failure) return 1 ;;
              *) printf 'deployment.apps/first\\ndeployment.apps/second\\n' ;;
            esac
          else
            printf '%s\\n' "$*"
            [[ "#{scenario}" != rollout-failure || "$*" != *second* ]]
          fi
        }
        export -f kubectl
        bash -c #{Shellwords.escape(command.fetch('script'))}
      BASH
      output, errors, result = Open3.capture3('bash', '-c', script)
      if scenario == 'success'
        assert result.success?, errors
        assert_equal [
          '-n arc-system rollout status deployment.apps/first --timeout=5m',
          '-n arc-system rollout status deployment.apps/second --timeout=5m'
        ], output.lines.map(&:strip)
      else
        refute result.success?, scenario
      end
    end
  end

  def test_bootstrap_orders_dependencies_without_running_provisioning
    script = <<~BASH
      export __name__=ci_check DEBUG=false
      source ./configure.sh
      function kubectl { printf 'kubectl %s\\n' "$*"; }
      function argocd { printf 'argocd %s\\n' "$*"; }
      _deploy_infra_apps
    BASH
    output, errors, result = Open3.capture3('bash', '-c', script, chdir: File.join(ROOT, 'scripts'))
    assert result.success?, errors
    assert_equal APPS, output.scan(/^argocd app wait (\S+) --sync --health --timeout 600$/).flatten
    assert_operator output.index('kubevirt/kubevirt'), :<, output.index('argocd app wait cdi')
    assert_operator output.index('cdi/cdi'), :<, output.index('argocd app wait tekton')
    assert_operator output.index('tektonconfig/config'), :<, output.index('argocd app wait kubevirt-tekton-tasks')
    refute_includes output, 'argocd app sync'
  end

  def test_bootstrap_waits_for_kubean_automatic_sync
    script = <<~BASH
      export __name__=ci_check DEBUG=false
      source ./configure.sh
      function kubectl { printf 'kubectl %s\\n' "$*"; }
      function argocd {
        [[ "$1" != admin ]] || printf 'password\\n'
        printf 'argocd %s\\n' "$*"
      }
      _deploy_in_cluster_apps
    BASH
    output, errors, result = Open3.capture3('bash', '-c', script, chdir: File.join(ROOT, 'scripts'))
    assert result.success?, errors
    assert_includes output, 'argocd app wait kubean --sync --health --timeout 600'
    refute_includes output, 'argocd app sync kubean'
  end

  def test_bootstrap_supports_host_and_ci_topologies_from_any_directory
    %w[false true].product(%w[false true], %w[false true]).each do |host_installer, multinode, sudo_vagrant|
      Dir.mktmpdir do |directory|
        FileUtils.mkdir_p([File.join(directory, 'ci'), File.join(directory, 'config'), File.join(directory, 'scripts')])
        %w[bootstrap.sh _common.sh].each { |name| FileUtils.cp(File.join(ROOT, 'ci', name), File.join(directory, 'ci')) }
        FileUtils.cp(File.join(ROOT, 'scripts/_utils.sh'), File.join(directory, 'scripts'))
        script = <<~BASH
          function vagrant { printf 'vagrant %s\n' "$*"; }
          function sudo {
            printf 'sudo %s\n' "$*"
            shift 3
            "$@"
          }
          export -f vagrant sudo
          bash "$TEST_ROOT/ci/bootstrap.sh"
        BASH
        output, errors, result = Open3.capture3(
          { 'TEST_ROOT' => directory, 'HOST_INSTALLER' => host_installer, 'TEST_MULTINODE' => multinode,
            'SUDO_VAGRANT_CMD' => sudo_vagrant, 'DEBUG' => 'false' },
          'bash', '-c', script, chdir: Dir.tmpdir
        )
        assert result.success?, errors
        names = multinode == 'true' ? %w[controller worker01 worker02] : ['aio']
        nodes = YAML.load_file(File.join(directory, 'config/pdf.yml'))
        assert_equal names, nodes.map { |node| node.fetch('name') }
        names.each do |name|
          assert_includes output, "vagrant halt #{name}"
          assert_includes output, "vagrant destroy #{name} -f"
        end
        expected = 'vagrant up --no-destroy-on-error'
        expected += " #{names.join(' ')}" if host_installer == 'true'
        assert_equal expected, output.lines.grep(/^vagrant up/).last.strip
        if sudo_vagrant == 'true'
          assert_includes output, 'sudo -n -H --preserve-env=VAGRANT_DEFAULT_PROVIDER,HOST_INSTALLER vagrant up'
        else
          refute_includes output, 'sudo '
        end
      end
    end
  end

  def test_bootstrap_installer_routes_phases_and_propagates_failures
    %w[host stopped running failure configure].each do |scenario|
      Dir.mktmpdir do |directory|
        FileUtils.mkdir_p([File.join(directory, 'ci'), File.join(directory, 'scripts')])
        FileUtils.cp_r(File.join(ROOT, 'ci/.'), File.join(directory, 'ci'))
        %w[main.sh _utils.sh].each { |name| FileUtils.cp(File.join(ROOT, 'scripts', name), File.join(directory, 'scripts')) }
        %w[install configure].each do |phase|
          File.write(File.join(directory, 'scripts', "#{phase}.sh"), <<~BASH)
            printf 'phase #{phase} %s %s\n' "$INFRA_COMPONENTS" "$INFRA_REVISION"
            [[ "$SCENARIO" != failure ]] || exit 23
          BASH
        end
        script = <<~BASH
          function git { printf '%s\n' "$TEST_ROOT"; }
          function vagrant {
            if [[ "$1" == status ]]; then
              printf 'installer %s (virtualbox)\n' "$SCENARIO"
            else
              printf 'vagrant %s\n' "$*"
            fi
          }
          export -f git vagrant
          bash "$TEST_ROOT/ci/provision_installer.sh"
        BASH
        host_installer = %w[host failure configure].include?(scenario)
        output, errors, result = Open3.capture3(
          { 'TEST_ROOT' => directory, 'SCENARIO' => scenario, 'HOST_INSTALLER' => host_installer.to_s,
            'SUDO_VAGRANT_CMD' => 'false', 'PROVISION_PHASES' => scenario == 'configure' ? 'configure' : 'install configure',
            'INFRA_COMPONENTS' => 'arc', 'INFRA_REVISION' => 'revision-under-test', 'DEBUG' => 'false' },
          'bash', '-c', script, chdir: Dir.tmpdir
        )
        if scenario == 'failure'
          assert_equal 23, result.exitstatus, errors
          refute_includes output, 'phase configure'
        else
          assert result.success?, errors
          case scenario
          when 'stopped'
            assert_includes output, 'vagrant up --no-destroy-on-error installer'
          when 'running'
            assert_includes output, 'vagrant ssh installer -- cd /vagrant/scripts; bash ./main.sh'
          else
            expected = scenario == 'configure' ? ['configure'] : %w[install configure]
            assert_equal expected.map { |phase| "phase #{phase} arc revision-under-test" }, output.lines.grep(/^phase /).map(&:strip)
          end
        end
      end
    end
  end

  def test_version_updater_bootstraps_uv_and_propagates_installation_failures
    %w[installed missing download-failure install-failure].each do |scenario|
      Dir.mktmpdir do |directory|
        bin = File.join(directory, 'bin')
        stubs = File.join(directory, 'stubs')
        home = File.join(directory, 'home with spaces')
        install_dir = File.join(home, '.local/bin')
        FileUtils.mkdir_p([bin, stubs, install_dir, File.join(directory, 'ci')])
        FileUtils.cp(File.join(ROOT, 'ci/update_versions.py'), File.join(directory, 'ci'))
        %w[ci/tekton ci/cdi ci/kubevirt-tekton-tasks management/argocd].each do |path|
          target = File.join(directory, 'scripts/resources', path, 'kustomization.yaml')
          FileUtils.mkdir_p(File.dirname(target))
          FileUtils.touch(target)
        end
        FileUtils.touch(File.join(directory, 'scripts/resources/management/kind.yaml'))
        { 'sh' => '/bin/sh', 'cp' => '/bin/cp', 'env' => '/usr/bin/env' }.each do |name, source|
          FileUtils.ln_s(source, File.join(bin, name))
        end
        %w[uv uvx].each do |tool|
          path = File.join(stubs, tool)
          File.write(path, "#!/bin/sh\nprintf '#{tool} %s\\n' \"$*\"\n")
          FileUtils.chmod(0o755, path)
          FileUtils.cp(path, bin) if scenario == 'installed'
        end
        installer = if scenario == 'install-failure'
                      'exit 1'
                    else
                      'cp "$STUBS/uv" "$STUBS/uvx" "$UV_INSTALL_DIR/"'
                    end
        curl = <<~BASH
          #!/bin/bash
          printf 'curl %s\\n' "$*" >&2
          [[ #{Shellwords.escape(scenario)} != download-failure ]] || exit 22
          printf '%s\\n' #{Shellwords.escape(installer)}
        BASH
        File.write(File.join(bin, 'curl'), curl)
        File.write(File.join(bin, 'make'), "#!/bin/sh\nprintf 'make %s\\n' \"$*\"\n")
        FileUtils.chmod(0o755, [File.join(bin, 'curl'), File.join(bin, 'make')])
        output, errors, result = Open3.capture3(
          { 'PATH' => bin, 'HOME' => home, 'STUBS' => stubs },
          '/bin/bash', File.join(ROOT, 'ci/update_versions.sh'), chdir: directory
        )
        if scenario.end_with?('failure')
          refute result.success?, scenario
          refute_includes output, 'uv '
          refute_includes output, 'uvx '
        else
          assert result.success?, errors
          assert_equal [
            'uv --quiet run --script ./ci/update_versions.py',
            'uvx pre-commit autoupdate',
            'uv run --no-project --with git+https://github.com/electrocucaracha/gh-updater.git gh-updater .',
            'make fmt'
          ], output.lines.map(&:strip)
        end
        if scenario == 'installed'
          refute_includes errors, 'curl'
        else
          assert_includes errors, 'curl -fsSL https://astral.sh/uv/install.sh'
        end
      end
    end
  end
end