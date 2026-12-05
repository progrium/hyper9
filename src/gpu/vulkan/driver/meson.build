h9_entrypoints = custom_target(
  'h9_entrypoints',
  input : [vk_entrypoints_gen, vk_api_xml],
  output : ['h9_entrypoints.h', 'h9_entrypoints.c'],
  command : [
    prog_python, '@INPUT0@', '--xml', '@INPUT1@', '--proto', '--weak',
    '--out-h', '@OUTPUT0@', '--out-c', '@OUTPUT1@', '--prefix', 'h9',
    '--beta', with_vulkan_beta.to_string(),
  ],
  depend_files : vk_entrypoints_gen_depend_files,
)

dep_h9_webgpu = dependency(get_option('h9-webgpu'))
dep_h9_tint = dependency('h9_tint')

h9_deps = [dep_h9_webgpu, dep_h9_tint, idep_vulkan_util, idep_vulkan_runtime,
           idep_vulkan_wsi, idep_mesautil, idep_nir]
if with_platform_x11
  h9_deps += dep_xcb_dri3
endif
if with_platform_wayland
  h9_deps += dep_wayland_client
endif

libvulkan_h9 = shared_library(
  'vulkan_h9',
  ['h9_device.c', 'h9_formats.c', 'h9_pipeline.c', 'h9_cmd.c',
   'h9_xfb.c', 'h9_dmabuf.c',
   h9_entrypoints, sha1_h],
  include_directories : [inc_include, inc_src],
  dependencies : h9_deps,
  c_args : [no_override_init_args],
  link_args : [vulkan_icd_link_args, ld_args_build_id, ld_args_bsymbolic, ld_args_gc_sections],
  link_depends : vulkan_icd_link_depends,
  gnu_symbol_visibility : 'hidden',
  install : true,
)

icd_file_name = libname_prefix + 'vulkan_h9.' + libname_suffix

h9_icd = custom_target(
  'h9_icd',
  input : [vk_icd_gen, vk_api_xml],
  output : 'h9_icd.' + vulkan_manifest_suffix,
  command : [
    prog_python, '@INPUT0@',
    '--api-version', '1.1', '--xml', '@INPUT1@',
    '--sizeof-pointer', sizeof_pointer,
    '--icd-lib-path', vulkan_icd_lib_path,
    '--icd-filename', icd_file_name,
    '--out', '@OUTPUT@',
  ],
  build_by_default : true,
  install_dir : with_vulkan_icd_dir,
  install_tag : 'runtime',
  install : true,
)

h9_devenv_icd = custom_target(
  'h9_devenv_icd',
  input : [vk_icd_gen, vk_api_xml],
  output : 'h9_devenv_icd.@0@.json'.format(host_machine.cpu()),
  command : [
    prog_python, '@INPUT0@',
    '--api-version', '1.1', '--xml', '@INPUT1@',
    '--sizeof-pointer', sizeof_pointer,
    '--icd-lib-path', meson.current_build_dir(),
    '--icd-filename', icd_file_name,
    '--out', '@OUTPUT@',
  ],
  build_by_default : true,
)
