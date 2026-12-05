import json
import os
import shutil

from BuildEnvironment import is_apple_silicon, call_executable, BuildEnvironment


def remove_directory(path):
    if os.path.isdir(path):
        shutil.rmtree(path)

def generate_xcodeproj(build_environment: BuildEnvironment, disable_extensions, disable_provisioning_profiles, include_release, generate_dsym, bazel_app_arguments, target_name):
    if '/' in target_name:
        app_target_spec = target_name.split('/')[0] + '/' + target_name.split('/')[1] + ':' + target_name.split('/')[1]
    else:
        app_target_spec = '{target}:{target}'.format(target=target_name)

    generator_target = '{}_xcodeproj'.format(app_target_spec)
    app_flags = []
    if target_name == 'Telegram':
        if disable_extensions:
            app_flags.append('--//Telegram:disableExtensions')
            app_flags.append('--//Telegram:enableShareExtension')
        if disable_provisioning_profiles:
            generator_target = 'Telegram:Telegram_simulator_xcodeproj'
            app_flags.append('--//Telegram:disableProvisioningProfiles')
        app_flags.append('--//Telegram:disableStripping')

    bazel_generate_arguments = [build_environment.bazel_path, 'run', '//{}'.format(generator_target)] + app_flags
    project_bazel_arguments = bazel_app_arguments + app_flags

    project_bazel_arguments += ['--features=-swift.debug_prefix_map']
    project_bazel_arguments += ['--features=swift.emit_swiftsourceinfo']
    
    xcodeproj_bazelrc = os.path.join(build_environment.base_path, 'xcodeproj.bazelrc')
    if os.path.isfile(xcodeproj_bazelrc):
        os.unlink(xcodeproj_bazelrc)
    with open(xcodeproj_bazelrc, 'w') as file:
        for argument in project_bazel_arguments:
            file.write('build ' + argument + '\n')

    call_executable(bazel_generate_arguments)

    xcodeproj_path = '{}.xcodeproj'.format(app_target_spec.replace(':', '/'))
    return xcodeproj_path


def generate(build_environment: BuildEnvironment, disable_extensions, disable_provisioning_profiles, include_release, generate_dsym, bazel_app_arguments, target_name) -> str:
    return generate_xcodeproj(build_environment, disable_extensions, disable_provisioning_profiles, include_release, generate_dsym, bazel_app_arguments, target_name)
