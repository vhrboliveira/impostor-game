// Package realtime is the WebSocket transport: it validates the origin, upgrades HTTP
// connections, authenticates the player through package room and runs the read and write loops
// of each connection. It contains no game logic.
//
// Close codes: 4401 (unauthorized), 4403 (left or removed) and 4404 (room expired) are final for
// the client; the others (1001, 1008, 1009, 1011 and 1013) mean "reconnect". docs/protocol.md says
// when each one is sent.
package realtime
