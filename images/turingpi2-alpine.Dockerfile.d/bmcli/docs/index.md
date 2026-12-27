# bmcli documentation

bmcli is the board management of this Turing Pi 2 BMC: node power, USB
and storage of the nodes, consoles, the board switch's VLANs and uplinks,
a REST API and a web GUI.

- [Usage](README.md): the command line, the state, the service, the API
  server.
- [REST API](API.md): the routes below `/api/v1`, login, tokens, errors.
- [Hardware](Hardware.md): what the BMC drives: node power, consoles, USB
  routing, the switch, VLAN and bond offload.

The web GUI: [/gui/](/gui/). On the BMC: `bmcli help`.
