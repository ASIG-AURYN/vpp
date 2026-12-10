# SPDX-License-Identifier: Apache-2.0
# auryn_spike: measurement nodes for extras/auryn/PROPOSAL.md (extras/auryn/spikes).

add_vpp_plugin(auryn_spike
  SOURCES
  auryn_spike.c
  node.c
  lpm.c
  vrf.c

  MULTIARCH_SOURCES
  node.c
)
