# Pinned upstream versions. Bump deliberately.
# 9front's GitHub mirrors (github.com/9front) stopped serving anonymous
# clones by December 2026, so drawterm comes from a fork that holds the
# pinned revision. The canonical repository is
# git://git.9front.org/plan9front/drawterm.
DRAWTERM_REPO=https://github.com/rvs/drawterm
DRAWTERM_REV=be39bbaa88fda83bf75be642d093b20956297c8c

# Where to fetch the 9front source from, tried in order until one has
# NINEFRONT_REV. github.com/9front/9front stopped serving anonymous
# clones by December 2026, so the first two are GitHub forks that hold
# the pinned revision, and the last is 9front's own server, whose git://
# port some networks block. The revision is checked out by hash, so any
# of them gives the same tree.
NINEFRONT_REPOS="https://github.com/aifoundry-org/9front https://github.com/rvs/9front git://git.9front.org/plan9front/9front"
NINEFRONT_RELEASE=11952 # "THIS WAS SUPPOSED TO BE FUN", Aug 2026
# The release's source: HEAD of /dist/9front in the release image.
NINEFRONT_REV=602faae9a52f342a40b086d10b23c71c82dd52d7
NINEFRONT_ISO_URL=https://9front.org/iso
# The release's 386 ISO, unpacked (zig build isoroot) into the 386 root
# the Pages workflow packs the web host's demo archive from. The hash
# is of the ISO after gunzip.
NINEFRONT_386_ISO_SHA256=068e8ff723a3e5b8c6fdec4862f53e0b7d04e04b3b54baca022b9d2fe869035f
# The release's amd64 ISO, unpacked the same way into the amd64 root CI
# runs the integration cases on (.github/workflows/ci.yml).
NINEFRONT_AMD64_ISO_SHA256=ee90b5e8a8d6b4ee8ad950322f91e338f698dae18c7f5e5800a650bbfa173fd9

# Go for the Linux Go fixtures and go-stdtest (design/epoch-0/linux-threads.md):
# GOTOOLCHAIN=go$GO_VERSION makes any installed Go fetch this exact release.
GO_VERSION=1.27.3

# Prebuilt static Unicorn, taken from the PyPI wheels: zig build lockstep's
# oracle (tools/lockstep.zig), linked only into the test tools. GPLv2, so
# never into h9 (design/epoch-0/retire-unicorn.md).
UNICORN_VERSION=2.1.4
UNICORN_WHEEL_URL=https://files.pythonhosted.org/packages/py2/u/unicorn
# name  wheel-platform-tag  sha256
UNICORN_WHEELS="
aarch64-macos macosx_11_0_arm64 8a7a94e67ce277c63112afa06640862b6c7395b8d42aec38f7a61a96c4b1658e
aarch64-linux-musl musllinux_1_2_aarch64 35ac021ead8c992b15a511be73bf703429e5d346136ae38e6307c3d852655341
x86_64-linux-musl musllinux_1_2_x86_64 73d2eb557cc0255f18c55b15951c46dff1c07f996588df4cea1b1bdc5d69b184
"

# An Alpine root for the Linux ABI's tests (design/epoch-0/linux-personality.md):
# the alpine:3.22.2 image's single layer from Docker Hub, by digest, unpacked
# into .local/linux/alpine-<arch> by `scripts/fetch.sh alpine-<arch>`
# (or alpine, for all three).
ALPINE_VERSION=3.22.2
ALPINE_REGISTRY=https://registry-1.docker.io
# arch  layer-digest (sha256 of the gzipped tarball)
ALPINE_LAYERS="
arm64 6b59a28fa20117e6048ad0616b8d8c901877ef15ff4c7f18db04e4f01f43bc39
amd64 2d35ebdb57d9971fea0cac1582aa78935adf8058b2cc32db163c98822e5dfa1b
386 13c6e95c06ae06f126f5e940d6d88c2fec0da715c80878ad225c76ad48d0a31e
"

# Alpine 3.22's aarch64 packages for the web host's Linux demo
# (src/web/linux.list), which runs on ha64, h9's own arm64 CPU. They're
# added to a copy of the arm64 root as .local/linux/alpine-arm64-web by
# `scripts/fetch.sh alpinearm64web`. Alpine's mirrors keep only each
# package's newest build, so a bump there means a bump here.
ALPINE_PKG_URL=https://dl-cdn.alpinelinux.org/alpine/v3.22/main/aarch64
# package-file  sha256
ALPINE_ARM64_WEB_PKGS="
jq-1.8.2-r0.apk 20e3b54393eecb2ee3c41a2f54e2401fadadf493b4de58a69fa09fa654c37ab5
oniguruma-6.9.10-r0.apk 486a30ba898571f8f391958494ef3982494dffbc56d368d477293c5159c5c192
sqlite-3.49.2-r1.apk 23cc7ebfee1170d2e6be5740ef5eae1c522691e164e399629f9147705370e8c9
readline-8.2.13-r1.apk 334af29dbf6b5a71a87af4d6a58e2967a8f711a51d00093de0e1498daf83ceb2
libncursesw-6.5_p20250503-r0.apk 419b375e8a4345e7172b1f0f3a3c57db61374f5408cdb875d9e860bd4c243aca
"

# Alpine 3.22's x86_64 packages for the workloads (tests/workloads):
# Python with pip, Node.js with npm, git, sqlite3, jq, xz, and bash, with
# the dependencies the base image doesn't have. They're added to a copy
# of the amd64 root as .local/linux/workloads-amd64 by `scripts/fetch.sh
# workloads`. Like the web demo's, a bump on the mirror means a bump
# here.
ALPINE_PKG_BASE=https://dl-cdn.alpinelinux.org/alpine/v3.22
# repository  package-file  sha256
WORKLOADS_AMD64_PKGS="
main python3-3.12.16-r0.apk 4bd1bf5b980cdf906c04a507258cfae8b44b3070d82b7c4cbf77ef2552bbdb06
main libexpat-2.10.0-r0.apk 8ff83a897b5393832edbd2a7500c37bab685a17d7821925d95460f01747dbac2
main libbz2-1.0.8-r6.apk 0c98810f9332bf1bb1b0acc64eaac4b101036689bffba9ea621416b4b3c190cd
main libffi-3.4.8-r0.apk 9a75cb9024693c1e52c3d8d7c9afb7c79e6e20f6c08df28effdb8dd816095083
main gdbm-1.24-r0.apk cb524a457ffbd9c79c6711d9ee883a64a5a9bc6aec4f4b4d047ee67527ac6e6d
main xz-libs-5.8.4-r0.apk 37e169b7b400304fa7027cab79f9c1c7a280e83acf6c95463384b8abb7ebb254
main mpdecimal-4.0.1-r0.apk 28f3d868efbc1e9093b95f4a3f6e74393acd4a37292fcb5c0e0e0612fe83fff3
main libgcc-14.2.0-r6.apk 04f3467bc967e705221a843fe4d3de5850db826e571686e0c0ed453d38cb5c59
main libstdc++-14.2.0-r6.apk 939f7c99898f3e8154207a17f4acbe8bc40437e1bb1b43f5525620ca9e452a2e
main libncursesw-6.5_p20250503-r0.apk aeafdfca68147b014705b4e2564639ade6345198debb522f2c6c51d32e417651
main ncurses-terminfo-base-6.5_p20250503-r0.apk 0815a5f0403974bb9c34d456e71dc9c0222cb5455d393bc63c44b573da3d7fe0
main libpanelw-6.5_p20250503-r0.apk 046257a4535a9ced124595a33053948f6bf8b2f02988fefd1108f514d213ad4b
main readline-8.2.13-r1.apk 520fa586c689144928191bee13e2c85ff4e170ad87d1471ec48e3e97611673d8
main sqlite-libs-3.49.2-r1.apk 7af9a58595642de91ea35d3d070cd38d969680a720ce76b14966859e6fb4af99
main python3-pyc-3.12.16-r0.apk b49968ff0d8e8378709d4ef6ea2e31b2e7b69b24945207b247bb6bf085ee1dce
main python3-pycache-pyc0-3.12.16-r0.apk b1b1732e093d34ce9c1e126fbc013c9299895ed5a09615d088e220e8303e227b
main pyc-3.12.16-r0.apk 3588fbae1376094b8c73f8300bfeb7ff394d17a666d407649f06d9072a3f2094
main git-2.49.1-r0.apk 42f4573799ffce0c7dd4954d2247eb882eb87360dc18637930624484ecfd1c90
main libcurl-8.14.1-r4.apk 3887f3b2e66b513cb0f8211af6369a0ffaf87270c05ed1f18f7313eddc6b3660
main brotli-libs-1.1.1-r0.apk 9e52618457762f65bf273f42d71db8084633a1e9d938ff2611015ba20d44a8cf
main c-ares-1.34.9-r0.apk 9b23aa07901ed64bde0be7ec544f8d2b29de80d996277dc861218c54fff8bc97
main libidn2-2.3.7-r0.apk 515cfe061176c7456ea3548651d0014084d77dd3774b78e2c944404ae75a41ff
main libunistring-1.3-r0.apk 989640e58f7646c0495c3950df36eb7b4df152d8150c2c888f8ab954fed8c908
main nghttp2-libs-1.69.0-r0.apk d6ee515d30d703e94b55ef9c0a02aea053313f654acbd2c655d18e3907ecb66a
main libpsl-0.21.5-r3.apk 1e79da4fa1364b7153b8950a363a6de0bef1d1b48d46fcb3b850cd4f233727b2
main zstd-libs-1.5.7-r0.apk 1bdd6e57cfbfbfd6e8481cad37ddd5d199950715bec1879b3afb600272dbb09e
main pcre2-10.46-r1.apk e0e0e3c5f3b4a37a77799a7367bb40dd38596be55f56f3bc60f2cb4b584f842c
main sqlite-3.49.2-r1.apk 7a2b13ff89bc350b2a04f6977054dbbf48a258eb7c240900028a1ab5b674f010
main jq-1.8.2-r0.apk dc73a46f8a2b0827fb6b0590f07d8f456a41f3fae44e34fe7e3a09b4329325e3
main oniguruma-6.9.10-r0.apk 52f7f6f99840f252d611ded9d72c8ecfdc99888391d6cbc33a7ba6703c271dfe
main xz-5.8.4-r0.apk 3d76841fc8d03c1226969f44f248363acefc13d51e243c34dfbb4b16b35bd2d5
main bash-5.2.37-r0.apk 8218982214f1b51f520d282b0c81d654846e974ce009e758acc6187bd64fe228
community py3-pip-25.1.1-r0.apk 9b17d8a160a41a93ebdd79bb24174788e310d31d07b4642d8416487696053979
main py3-setuptools-80.9.0-r0.apk 53d35a4530371f61481fc800f18f226f68b3600140b851f902764bc91a7273db
main py3-packaging-25.0-r0.apk 06ab1a2853857e1f53da6c4fceaec25ec3c942c24071f6598396d4e18ec68769
main py3-parsing-3.2.5-r0.apk eb98adcfe7a7242b8e4ff77a894e4b8ca3e5a62539c8fa96bc8d07ab9f49c38d
community py3-pip-pyc-25.1.1-r0.apk e729558f32b18993f7dd3461c409e274a7be2c91686a9110e7a931a26ecbc07a
main nodejs-22.23.5-r0.apk 4584849b54f667cbb526778b05f5f414c01d3598e6c97afba77650a1a22c8475
main ada-libs-2.9.2-r4.apk 183fd6d3164c8236b578b410d5ad9b19204d7d06f3dd60075c6a5466289fd483
main icu-libs-76.1-r1.apk 0d6d3b9173f388f7450b168f8a98647f21356d1d4e5ae414e160db2843c6a2c8
main icu-data-en-76.1-r1.apk bdb3507fd8eb21d0934ae2cc986f416d76d085dc27ca6b86b75643214eb5d0cb
main simdjson-3.12.0-r0.apk e051fefd290e6b3658e5510a09785df6db2a2b2291f69f6ddfceefc03d7a811d
main simdutf-7.2.1-r0.apk a29bb33167c1e2d478dab9e83172a8a455db41d62dcdfe34f680c4f18572bea0
community npm-11.6.4-r0.apk d99a0e253f190f513fb80c1dfb7032dbb0a423f37c43b1e7fc333f2b29ddab1c
"
# h9wl's Linux root (design/wayland-compositor.md): Wayland's and
# xkbcommon's libraries and headers, Xwayland, and xterm with a font, over
# the amd64 Alpine root, with the X11 headers that the musl builds of the
# Vulkan driver (design/vulkan-driver.md) compile their X11 WSI against.
# Resolved against v3.22's indexes, leaving out what the base root has.
GUI_AMD64_PKGS="
main wayland-libs-server-1.23.1-r3.apk 4e799eaec00a74f5a268e36b8985353fbb6be17442d5fecf825b2e7fb0ac2e4a
main libffi-3.8.2-r0.apk 182529c1b7bac25527fcc1ac2f74209ededa60c37b508328426a9f746faebcfe
main wayland-libs-client-1.23.1-r3.apk 1772469c9f58e9ae06c03905a42844fb87cc060c16555c6182c4015fd19c46fa
main libxkbcommon-1.8.1-r2.apk 8b7424f706e47e9e1123acb625323816191499334fcfc2ecae2d1a03805866b7
main xkeyboard-config-2.43-r0.apk ada308f15e725bca0fe8c75f64cf088c0be4df844d8d07ebad416ddfcaddaf40
main libxml2-2.13.9-r2.apk 860fee4cdcb0e6c0ce44fcb12e1bf7f9ff0159bc23a48be96223d7c4495204f6
main xz-libs-5.8.4-r0.apk 37e169b7b400304fa7027cab79f9c1c7a280e83acf6c95463384b8abb7ebb254
community xwayland-24.1.9-r0.apk fe26872fb4721d5fb103b325285d461436d7c59acc2aa99e4c66172f8ca235fd
community xorg-server-common-21.1.19-r0.apk 83625fc6833f33f7622613f11a0d391d112c22dcebbc56445e822b95db9dc5f6
main xkbcomp-1.5.0-r0.apk 8558dc0e7f09516fce73c575da3c3c2bdec4019fe8537f7a91d642aebdb2444f
main libx11-1.8.11-r0.apk 97663f719b7e182d628eb08af97d885b83c7b2cdda073f2afe1eb999641f8398
main libxcb-1.17.0-r0.apk b46b8cbf0098fc320ebb6d29ed3df47516b5b45c06a5aeee363078c5b7781447
main libxau-1.0.12-r0.apk cc1cb2d10587aa1ab850ac881f3223574555bf7acf7bce5e3c46d2c95534e95c
main libxdmcp-1.1.5-r1.apk 2d26da8177d27a870067eba372ef0c01b0229e10a084b5d58449f094068255e7
main libbsd-0.12.2-r0.apk 22f0a114fb8cbe8d828f48b9fe44f0119d7131fcfa5370c9841b017f2f678137
main libmd-1.1.0-r0.apk 47294e0d7bf7763ae4e22f49b1bd6ee8fc3cd0af1b86e1cc8a5a352abd4e8d08
main libxkbfile-1.1.3-r0.apk 910e378a2d57e4b7bbe8cb9837e344871726d2df401f96d84d301d415c35fdf7
main mesa-gl-25.1.9-r0.apk b7167582a31a98926923d2d139cde5fd4732dd04842c67ac3124786990198b64
main mesa-25.1.9-r0.apk aa23ac67f7ba4d0d0330246e9313992c057fe33905072b32f4eb6bf9326cb7a3
main llvm20-libs-20.1.8-r0.apk d0926e20a9e2e65f03f673c1d9d2e69f807e5858920146a0eaedaa68b30fe443
main libgcc-14.2.0-r6.apk 04f3467bc967e705221a843fe4d3de5850db826e571686e0c0ed453d38cb5c59
main libstdc++-14.2.0-r6.apk 939f7c99898f3e8154207a17f4acbe8bc40437e1bb1b43f5525620ca9e452a2e
main zstd-libs-1.6.0-r1.apk 104620bbdad7095d3849b79c6b3acdff656c4699b83a6fba79adbe26e1cc65b6
main spirv-tools-1.4.313.0-r0.apk aee0231895638719480f05cc328b45d132afb09030f8957d5ba3a930cc06b9c2
main libdrm-2.4.124-r0.apk ca2beab3bf4cc373f2e1e3e24d9897326b6859cdc7dfa747c9278076c1be38da
main libpciaccess-0.18.1-r0.apk cc1f2697e70ee0eedc57f7de863a21b605445ef82412975d84c6a404a2f5b59c
main hwdata-pci-0.395-r0.apk 601438d3bf344a8ba1b44f9b9ee71db83e8bed182692a04b1d5a4e1aa0a16df7
main libelf-0.193-r0.apk b8df03bd86f172aa1741790592056e6d6588247ddf6473920fa32cd7cc681f6a
main libexpat-2.11.0-r0.apk 58198ddd87e8689edb21ebae5ac4d11034b2ad0bf032befea9740be13c61d872
main libxshmfence-1.3.3-r0.apk e918449bbfbc52585f29341d1dafeb217507e48ee02a0ec9080da954d5b8cd0e
main libxext-1.3.6-r2.apk a810d2fe785927bdee31c2b2610920925ebb9a6480f0f5e397b959695296a819
main libxxf86vm-1.1.7-r0.apk 1c2667811094b57a2e2e81d068f207071695559163d2e955027c72a26db53385
community libxfont2-2.0.7-r0.apk 1cb9580200ac775f07b3dc31567cc448a3cce4ebfb136896234d0aa55e86a8f7
main libfontenc-1.1.10-r0.apk 233dee64409f1c41fd5178d7abf9859056127a9b477c54ebc4d928f3603c9be7
main freetype-2.13.3-r0.apk 82cf77ed8ad409f41e2234e66dfcf6fb520906dec4a46ab2ad952b1a4001fa03
main brotli-libs-1.1.1-r0.apk 9e52618457762f65bf273f42d71db8084633a1e9d938ff2611015ba20d44a8cf
main libbz2-1.0.8-r6.apk 0c98810f9332bf1bb1b0acc64eaac4b101036689bffba9ea621416b4b3c190cd
main libpng-1.6.59-r0.apk b1edbc6f993b91dce6097dec1aab3b37f081ec70454de69dd573cf53e784f096
main libepoxy-1.5.10-r1.apk 8fca3a5186fce76a4e037a4ec97f03fc7d93cd8f342d045e50d2d5730f97e3e2
main mesa-gbm-25.1.9-r0.apk 73b3d187298e6f11e76bb0d63420604a9647d8620ff8306257b02545b68ae85f
main pixman-0.46.4-r0.apk f6f096fe91b7cb1fdf05a662173a1eaa4cd556e41b7d09fc0ebde29a8f876407
main libtirpc-nokrb-1.3.5-r0.apk f9bed85076608e765fdbaddf793626194f71e1c95bd8ba491df4ade02aead68e
main libtirpc-conf-1.3.5-r0.apk 143b8b7cf7473ab1e22b768378eb6a9c84d63cec5c182a49d34ea54a1f00d985
community libxcvt-0.1.3-r0.apk 16fb87c3f810f8b4b8031218f5032c683d997d143c907d73cc3231cacc72159f
community xterm-399-r0.apk c25fcfd0385e0552f74a0e61add472039e9992b4d32e1b922a31aa2e7b3b5338
main ncurses-terminfo-base-6.5_p20250503-r0.apk 0815a5f0403974bb9c34d456e71dc9c0222cb5455d393bc63c44b573da3d7fe0
main libice-1.1.2-r0.apk 879841530ebf62774229e10207aaff5bec9827af5395de9a0e3dbf95b70850a6
main libxaw-1.0.16-r1.apk 2d0a062982b0c71ce03508d5135b5053f34dac1b28bded4687929a6b81bd94dd
main libxmu-1.2.1-r0.apk 40573b2ad3deaabcfa1957958406d3ba445277932545a0da7c35797a1f38458f
main libxt-1.3.1-r0.apk 3d5ed8776f91e3cd964e71796452f209e73407caeecd74c43b232ffb76349de2
main libsm-1.2.5-r0.apk 50da150719c6f641ab47ed2bc0cf907574cd80acd076ca22934a5f66ce8feeb1
main libuuid-2.41.6-r1.apk eb8fa9e042b51443a6ac8c9fa4d1dca5a1a458c5f3980bffa5167f005f47a504
main libxpm-3.5.19-r0.apk 8307797f83c34319238a039068dcc8d185a4a730d351a0bb304abc113fa000d8
main libxft-2.3.8-r3.apk e3c5353845bcaf1890f2d9153a0d58565e71216ad7aa4c17a76ca7b3375275cf
main libxrender-0.9.12-r0.apk f3f8b79c792c27301ec0059ae13e9043c6d829e81bc1466c68c10c39a6a61490
main fontconfig-2.15.0-r3.apk 4965295a16e09af6e3a8d6898da50883fc604fabddde8157e6c3e5f8e789f3fb
main libncursesw-6.5_p20250503-r0.apk aeafdfca68147b014705b4e2564639ade6345198debb522f2c6c51d32e417651
main font-dejavu-2.37-r6.apk e28077cd39ee9b24c270b88e07604b68cfdf85910a2d1b439c2123f9a63ff48c
main encodings-1.0.7-r1.apk 1a408c852aad9058d0f51be7fca11dafe09f2579a5ecf1c92a8ab42ac80021ee
main mkfontscale-1.2.3-r1.apk 04ed90a420ea1ce77fc2ea0c7f883c8b33128c4dbcac3a0aece0e69b018ff1f5
main wayland-dev-1.23.1-r3.apk f1c36a2b5293f9cfac82e43b7f8379b26bec3261b97b34796e35be82832d45a0
main libxkbcommon-dev-1.8.1-r2.apk 568648d7f0a85203a1e963e3351d9d044e4b2a1ed38d2e4d1e48fc2a69a26782
main libxcb-dev-1.17.0-r0.apk af6b372f28fa01b22e49f3e2eeda903b12958a8a57bb8b3010f07ca06e1405bd
main libx11-dev-1.8.11-r0.apk e3a665c0f698f6f983141a9a2437279e403f1efcf2271269a48907a4d1a0de11
main libxshmfence-dev-1.3.3-r0.apk c13c45a77f079bd88d79f451c19dda363b5d6084560dbc987d3875edc0ed5b25
main xorgproto-2024.1-r0.apk a2867ed1f059055ca06e97a3254a38658624137469d87cbbca8b591502f14655
main libxau-dev-1.0.12-r0.apk 357674c932d4be9a9d7a31065f5ffba1f8acd402b855ef661af681aec68bfeb7
main libxdmcp-dev-1.1.5-r1.apk ba70021d0c95ab727a61382491160cd1b8d7d902d5b21e4c891c4e6362a15de2
"
# The same packages for the arm64 Alpine root, from v3.22's aarch64
# indexes, for h9wl on arm64 hosts (HVF and arm64 KVM).
GUI_ARM64_PKGS="
main wayland-libs-server-1.23.1-r3.apk 722c461428ee7957c98b72f713cf20403a4dd18ac380a778d22ad8303f9f59d9
main libffi-3.8.2-r0.apk e29da42c85b8c3cbc4dfd08c9926b23c2e7ee98a84be6724b50b22208da3109a
main wayland-libs-client-1.23.1-r3.apk 9481b11de37951462cf26a8309e410346455f67b17f7f2d48f0d2326c522ebee
main libxkbcommon-1.8.1-r2.apk 8a37b225bae2144e7caa0e7f01d7d65c6d9a8493ed640ca2a7a3836af70883dc
main xkeyboard-config-2.43-r0.apk d0ba36ffc8d6b8614ec6d7ef5a2ef9edbb6f9016473ae9c077df3d0d9de38049
main libxml2-2.13.9-r2.apk 371a40f73b2a2c8670397f749b23ad3f06b0bc376cca5a7e42ab312691faf4e9
main xz-libs-5.8.4-r0.apk 8a64b55223f29e24f934ccbc8167d535b913bf923dab5e14de7946a7c36091a7
community xwayland-24.1.9-r0.apk d8f69eb0b85c83a2be59973f58b2b83ea60e9f72c8f8560138159000f5e067cb
community xorg-server-common-21.1.19-r0.apk 16597359da21ff41b97e58b0bec534bbb0e132c81cf09b6f07ab66e1e631eef8
main xkbcomp-1.5.0-r0.apk e148f98d4565d830b18e72e8ce7919e74f7bc2e3fda2d1eb7bbe53e093eee3aa
main libx11-1.8.11-r0.apk 727ebb88fd3162b667dfd8a0cf3c33034329b6549cf80d52cfccf6acf349ca2a
main libxcb-1.17.0-r0.apk c7d7f55f5ea61eefc749201a041e774ad60a5e0ca4d59acc89eb56f6c201b08f
main libxau-1.0.12-r0.apk 1dcbaf3a2995c60ba9f442e580eea9e03a1d68898b54bdc9eeba25a68124888b
main libxdmcp-1.1.5-r1.apk 6988bfc23df3e551de62de498bbe661963f13bac2c48b501d82ddd0a3d3eafe5
main libbsd-0.12.2-r0.apk 8a51acec613887f12a294685465c17b0d03f2c9b1adfae805d8e6b8d8421cd77
main libmd-1.1.0-r0.apk b1624431ed1932069c17b02f21e1fb2c8d4db42c3be1e2f8c5a22ccac27b78aa
main libxkbfile-1.1.3-r0.apk 08d6984dfef244805b3b8cf9442a7b2a3601c336f8991f4f5a8a4978fadfb891
main mesa-gl-25.1.9-r0.apk 1f176af7ff3774488f2adec3b5b4230a5a43694503665822ba8048c3bf40b29b
main mesa-25.1.9-r0.apk 660513189e77904f5eb9aae236b9b0e1985dc4151800009fd5c2b86409fd8733
main llvm20-libs-20.1.8-r0.apk c4fa059fd8ccd4d35459b05124ef168ddb9837ceb4ccc3b5cdcc2e03c46ae706
main libgcc-14.2.0-r6.apk ba1835eec3ad8a120efd3d5020e561d53553a0513763a08f509e3ce6d4baa9ca
main libstdc++-14.2.0-r6.apk 0d2f054057a4f932e985a129eccb79908b40964185139a0a609aed3032aba064
main zstd-libs-1.6.0-r1.apk 0d614fab1cf67b1a1258c979a6d3e9875084731ada7bfd499090f083ca506bed
main spirv-tools-1.4.313.0-r0.apk 9be9008afbb2afc1493b34adc06954b44d7e5caa6a31965c04a7a97984b622c5
main libdrm-2.4.124-r0.apk e966fb3fc167255ed3de436134425e6207a38438e4df2e54ee807431ab4230f3
main libpciaccess-0.18.1-r0.apk 22d0bb3ebc355338468b587325b5b624b9cf9ba10151918b48c6f7a575bb248a
main hwdata-pci-0.395-r0.apk 12712707e3abe413e3dec75a81143e90250e20f2ba606b6ca916f82e90ad8fe3
main libelf-0.193-r0.apk cbc2cbd52e27a381f17892392417fecfbeaba354479d3acd923cf57967d1b25a
main libexpat-2.11.0-r0.apk fd28ec2d3e5d8c6e424d957f4cdbf69c02725c3ac56b19bf7267c02facaaa7ec
main libxshmfence-1.3.3-r0.apk f001aafcd3e407c6d054234b25bc9f46591ba7c4eeb9c705d79c31cb6a9231ef
main libxext-1.3.6-r2.apk 350f7644ff73f655f448f3df8c8ef98310fbcdeb64ddf22672b75dab66d4efc0
main libxxf86vm-1.1.7-r0.apk d0a5c5b6ff85adc945a5642f233465f131d47e4d09f53bb7d0fc23be5889411b
community libxfont2-2.0.7-r0.apk a29810d14c3b998f1bc52b89a304e1bf3ac272cd834095bfee8edb1292698ca9
main libfontenc-1.1.10-r0.apk 1b41a9f2fe7547312fd1fc0f38e6661020957acdf32f492f3dcb0b1cb0996b23
main freetype-2.13.3-r0.apk 0cb7c95edd545b634912d869ff6c50deeedde9b0d18cdc4f934ff9ef816bb1b3
main brotli-libs-1.1.1-r0.apk c4ecb26f02ab93c7e41c019c98bf024bd6d90593be308a003bc516806732500e
main libbz2-1.0.8-r6.apk 1d588037cc45108acafdbb1507e9f683019a8816fb74d9aba9b0a2dc099463c4
main libpng-1.6.59-r0.apk 93132da4155e062e12347aca01a761491b8fc40a1ffa955bd588d911550f2bdf
main libepoxy-1.5.10-r1.apk aa818d59644621049ef438121b0a70e1f7c55d5b30c56edff40119d751582ffa
main mesa-gbm-25.1.9-r0.apk 553ed5524c9b920f0bc4e99c09a860b597906656465efc316cb312519ebb867b
main pixman-0.46.4-r0.apk 35128ab74fdcdc1cd1edc3621905a9520396b332ac756cc01e0df3a2471756c7
main libtirpc-nokrb-1.3.5-r0.apk 13b219901921fa4f9106d5666982b3a6e2a47bbd4eaba8e048c9c3657a90296b
main libtirpc-conf-1.3.5-r0.apk 2e46078d0bdf8451d15950cf0abc6402e5ffd4fe52226c15b9a49b0047066d5f
community libxcvt-0.1.3-r0.apk c15f9fe60eac001ab9eb1158e817d637717e35c6e77020e0aebb732b2b8e3957
community xterm-399-r0.apk e7099215b8478d12dec00451c4305a5b32fa7960800a99946dfcc0191a00de24
main ncurses-terminfo-base-6.5_p20250503-r0.apk 3d37403e0b5ab9eb0c1ce269444e4a385faec9fe6af452c1c6956806b13d2bd6
main libice-1.1.2-r0.apk 484f710085bf92e3de3df63905c9bfca8ef6bebd20d2ee572bfb1aefd98c5bd9
main libxaw-1.0.16-r1.apk 4ffdde96d3f74ff056cc0b55eac4b1f1c584f5cd297c0fbe558432774ee8ed41
main libxmu-1.2.1-r0.apk 5c9a830e253924c7dac2ff0e09c0d454c076e66c9c65fa957fa6e3be2a3f8497
main libxt-1.3.1-r0.apk 09f38d72e9f0ad1eded9a47f593efdcfd2a00c30453a6492a27518faaa84b97e
main libsm-1.2.5-r0.apk f13ad7bd2d14745a2285b3626c7ed21f038a399de9c7ba48132886b67a42e24b
main libuuid-2.41.6-r1.apk 24e944e8270c0626a0c2083bcdd4f3ee636923ca1f86fc32caa22c5462ce26b9
main libxpm-3.5.19-r0.apk 5a284dfda0a4c9266f3df8f0289124933b37c972d00a8491c29bdb8996154f42
main libxft-2.3.8-r3.apk 4778715c09bfdfb0627181e1f669970871c50f0efd5f6cc68c46d61b524f44c5
main libxrender-0.9.12-r0.apk c5ca01bcebe58393b17257251b4a36d7c4363052e780f3cb966365d9208a51ce
main fontconfig-2.15.0-r3.apk a8bb31f32197dc18297aa3a618f630ed7c3efdfb875caa8a7b1fc2648834cbea
main libncursesw-6.5_p20250503-r0.apk 419b375e8a4345e7172b1f0f3a3c57db61374f5408cdb875d9e860bd4c243aca
main font-dejavu-2.37-r6.apk 24b82f5811626adeef883b761ce567df0ad2b21359fee6c519296bb75f7cfe71
main encodings-1.0.7-r1.apk 0a69f41369127085569be0e5fdc0d71453e70b8164fd79d98b6936f256de2f1b
main mkfontscale-1.2.3-r1.apk dd87a99312a7c5ab8c66f8e7148e2ddf199fb120869e94c8f53fdb7070c7da1e
main wayland-dev-1.23.1-r3.apk 4b22b29fe001b51d0524467fbecd0610ebefe00e1902da2170834d29c40f1d32
main libxkbcommon-dev-1.8.1-r2.apk 9d31d4c91ed851af2c400d1de6c4e19e5a0064b33d6e6fb80ca674ee561fe056
main libxcb-dev-1.17.0-r0.apk 5e1ea3af957f708666a6b357f481fee495954c8bcfca3ab7a35d3daae560b2e4
main libx11-dev-1.8.11-r0.apk 95638f775f815b0589c699ed91aab8ec2f9903144cf8feccbaac695485f27c14
main libxshmfence-dev-1.3.3-r0.apk 9dc1d4033f22cb5e19e59aca473f452ffbc46874a6917cb8e0a18ba7db2e7dc6
main xorgproto-2024.1-r0.apk 0fc0bd548f73f5036d50d650ef35c410e20f9b4f7a1649a1f0ba48aad84627fb
main libxau-dev-1.0.12-r0.apk 849119d0b835fa1800e2c8e6992fb2743c7939f6435ad945da78fd149ff73e92
main libxdmcp-dev-1.1.5-r1.apk d1fd95867780e8aacdb4b55c73064d04ad5000adab28e52f158ae3d9312ac176
"

# diod, the 9P2000.L server the [dotl] cases run against (design/epoch-0/dotl.md),
# from Ubuntu 24.04's packages with the libraries it links, so no build
# is needed: `scripts/fetch.sh diod` unpacks them into .local/diod, with
# .local/bin/diod running it. x86_64 Linux only; elsewhere those cases
# are skipped. GPLv2: dev and CI only.
DIOD_DEB_URL=http://archive.ubuntu.com/ubuntu/pool
# path  sha256
DIOD_DEBS="
universe/d/diod/diod_1.0.24-5.1_amd64.deb afeca7f1839d5ed0a133aa5b0151b12742faabe516c5ffc3633e73afe0f3a9a0
universe/l/lua5.1/liblua5.1-0_5.1.5-9build2_amd64.deb 2faa6821017f587d016afac1a30e092cc33fcc4ca0afac3349b6523aa8ade5bd
universe/m/munge/libmunge2_0.5.15-4build1_amd64.deb 944e4d5b2c19c7351a3816daf569eda36cbd245102e8d33d178e54e6e560184f
main/t/tcp-wrappers/libwrap0_7.6.q-33_amd64.deb 36118b862539868408ee056411d6e470068d14c46e5296b29bfb744770f5d2ce
"

# ZeroFS, the 9P2000.L.Z server the [dotl] cases also run against
# (design/epoch-0/dotl.md), built from source at this release with the host's
# cargo: `scripts/fetch.sh zerofs` puts it in .local/bin/zerofs.
# Without it, those cases skip. AGPLv3: dev and CI only.
ZEROFS_REPO=https://github.com/Barre/ZeroFS
ZEROFS_VERSION=2.3.6
ZEROFS_REV=9e5497ff22641531bafcb6b0d3072cf0df636f85

# Binaryen for the web build's Asyncify pass (scripts/fetch.sh binaryen):
# 133 can't read the DWARF in a Debug build's module.
BINARYEN_VERSION=132.0.0

# Dawn, for the GPU device (design/gpu-device.md, -Dgpu=dawn) and the
# guest's wire client (zig build gpu-client). The head of Dawn's
# chromium/8202 branch. The wire format changes between revisions, so
# the server h9 links and every guest client are built from this one.
# `scripts/fetch.sh dawn` clones it into .local/src/dawn with its DEPS,
# and unpacks the prebuilt host libraries scripts/dawn-build.sh makes
# into .local/dawn/<target>, from $H9_DAWN_DIST (during the gpu-spike,
# the project's shared folder).
DAWN_REPO=https://dawn.googlesource.com/dawn
DAWN_REV=a8085ae401b810dd83014e3170a0523382193c82

# Mesa, for the guest Vulkan driver (design/vulkan-driver.md): its Vulkan
# runtime and WSI, with src/gpu/vulkan/mesa.patch, built by
# scripts/vulkan-driver.sh. The mesa-26.3.1 tag.
MESA_REPO=https://gitlab.freedesktop.org/mesa/mesa.git
MESA_REV=fec8830e9c94b1d67f3d8469467d5529fb2978cd

# llama.cpp, for the GPU device's demo (scripts/llama-gpu-demo.sh): built
# for the guest with ggml's WebGPU backend over libwebgpu_h9. Its
# ggml-webgpu follows Dawn's webgpu.h closely, so a bump here may need a
# Dawn bump too.
LLAMA_CPP_REPO=https://github.com/ggml-org/llama.cpp
LLAMA_CPP_REV=0a069810e605f3d5486bfea489164dba46647614
