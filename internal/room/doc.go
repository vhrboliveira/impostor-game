// Package room holds the application logic of a room: creating and joining one over REST (Service)
// and the live game (Manager), with one actor goroutine per active room that processes commands in
// order, applies the rules from package game and sends each player a snapshot (see
// docs/architecture.md).
//
// It defines the small interfaces it needs; package storage implements Store and LiveStore, and
// package realtime implements Client, so room never imports the database or transport layers.
package room
