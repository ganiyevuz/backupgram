package main

import (
	"reflect"
	"testing"
	"time"
)

var policy = Retention{Days: 7, Weeks: 4, Months: 3}

func obj(db string, stamp time.Time) RemoteObject {
	name := db + "-" + stamp.Format("20060102-150405") + ".dump.gpg"
	return RemoteObject{Key: ObjectKey("p", db, name), Size: 10, DB: db, Stamp: stamp}
}

func TestPlanUploads(t *testing.T) {
	now := at(2026, 11, 24, 12)
	fresh := LocalFile{Name: "db-20261123-040000.dump.gpg", Path: "/x/a", DB: "db", Stamp: at(2026, 11, 23, 4), Size: 10}
	same := LocalFile{Name: "db-20261122-040000.dump.gpg", Path: "/x/b", DB: "db", Stamp: at(2026, 11, 22, 4), Size: 10}
	resized := LocalFile{Name: "db-20261121-040000.dump.gpg", Path: "/x/c", DB: "db", Stamp: at(2026, 11, 21, 4), Size: 12}
	expired := LocalFile{Name: "db-20261010-040000.dump.gpg", Path: "/x/d", DB: "db", Stamp: at(2026, 10, 10, 4), Size: 10}
	files := []LocalFile{fresh, same, resized, expired}
	remote := map[string]int64{
		ObjectKey("p", "db", same.Name):    10,
		ObjectKey("p", "db", resized.Name): 11, // an interrupted or replaced upload
	}
	k := newKeeper(policy, now, map[string]bool{"db": true}, files, nil)

	uploads, present := PlanUploads(files, remote, "p", true, k)
	var keys []string
	for _, u := range uploads {
		keys = append(keys, u.Key)
	}
	want := []string{ObjectKey("p", "db", fresh.Name), ObjectKey("p", "db", resized.Name)}
	if !reflect.DeepEqual(keys, want) || present != 1 {
		t.Errorf("prune on: uploads %v present %d; want %v present 1", keys, present, want)
	}

	uploads, _ = PlanUploads(files, remote, "p", false, k)
	if len(uploads) != 3 {
		t.Errorf("prune off: %d uploads, want 3 (the expired one too)", len(uploads))
	}
}

// A backlog goes up newest first, so a sync cut short by S3_SYNC_TIMEOUT has sent the
// newest copies; equal stamps go by database, then by name.
func TestPlanUploadsNewestFirst(t *testing.T) {
	now := at(2026, 11, 24, 12)
	file := func(name, db string, stamp time.Time) LocalFile {
		return LocalFile{Name: name, Path: "/x/" + name, DB: db, Stamp: stamp, Size: 10}
	}
	files := []LocalFile{
		file("beta-20261121-040000.dump.gpg", "beta", at(2026, 11, 21, 4)),
		file("alpha-20261123-040000.sql.gz.gpg", "alpha", at(2026, 11, 23, 4)),
		file("gamma-20261122-040000.dump.gpg", "gamma", at(2026, 11, 22, 4)),
		file("beta-20261123-040000.dump.gpg", "beta", at(2026, 11, 23, 4)),
		file("alpha-20261121-040000.dump.gpg", "alpha", at(2026, 11, 21, 4)),
		file("alpha-20261123-040000.dump.gpg", "alpha", at(2026, 11, 23, 4)),
		file("gamma-20261124-040000.dump.gpg", "gamma", at(2026, 11, 24, 4)),
	}
	live := map[string]bool{"alpha": true, "beta": true, "gamma": true}
	uploads, present := PlanUploads(files, nil, "p", true, newKeeper(policy, now, live, files, nil))
	var got []string
	for _, u := range uploads {
		got = append(got, u.File.Name)
	}
	want := []string{
		"gamma-20261124-040000.dump.gpg",
		"alpha-20261123-040000.dump.gpg",
		"alpha-20261123-040000.sql.gz.gpg",
		"beta-20261123-040000.dump.gpg",
		"gamma-20261122-040000.dump.gpg",
		"alpha-20261121-040000.dump.gpg",
		"beta-20261121-040000.dump.gpg",
	}
	if !reflect.DeepEqual(got, want) || present != 0 {
		t.Errorf("uploads %v present %d\nwant    %v present 0", got, present, want)
	}
}

// Each database's newest dump goes before every older one, the smallest first, so one that
// takes the whole time limit holds up no other database's newest copy.
func TestPlanUploadsLargestNewestLast(t *testing.T) {
	now := at(2026, 11, 24, 12)
	file := func(db string, day int, size int64) LocalFile {
		stamp := at(2026, 11, day, 4)
		return LocalFile{Name: db + "-" + stamp.Format("20060102-150405") + ".dump.gpg", DB: db, Stamp: stamp, Size: size}
	}
	files := []LocalFile{
		file("aaa", 24, 9000), file("aaa", 23, 8000),
		file("mmm", 24, 50), file("mmm", 23, 40),
		file("old", 20, 30), // its newest dump is older than the others' second ones
		file("sent", 24, 5), file("sent", 23, 1),
	}
	remote := map[string]int64{ObjectKey("p", "sent", files[5].Name): 5}
	uploads, present := PlanUploads(files, remote, "p", false, newKeeper(policy, now, nil, files, nil))
	var got []string
	for _, u := range uploads {
		got = append(got, u.File.DB+" "+u.File.Stamp.Format("02"))
	}
	want := []string{"old 20", "mmm 24", "aaa 24", "aaa 23", "mmm 23", "sent 23"}
	if !reflect.DeepEqual(got, want) || present != 1 {
		t.Errorf("uploads %v present %d\nwant    %v present 1", got, present, want)
	}
}

func TestPlanPrune(t *testing.T) {
	now := at(2026, 11, 24, 12)
	objects := []RemoteObject{
		obj("db", at(2026, 11, 23, 4)),   // daily
		obj("db", at(2026, 11, 1, 4)),    // a Sunday and the 1st: weekly
		obj("db", at(2026, 11, 10, 4)),   // a Tuesday, age 14: expires
		obj("stale", at(2026, 9, 10, 4)), // a live database's only copy: kept
		obj("stale", at(2026, 9, 9, 4)),  // an older copy of it: expires
		obj("gone", at(2026, 9, 10, 4)),  // a dropped database (not in last/): expires
	}
	live := map[string]bool{"db": true, "stale": true}
	got := PlanPrune(objects, newKeeper(policy, now, live, nil, objects))
	want := []string{
		ObjectKey("p", "db", "db-20261110-040000.dump.gpg"),
		ObjectKey("p", "gone", "gone-20260910-040000.dump.gpg"),
		ObjectKey("p", "stale", "stale-20260909-040000.dump.gpg"),
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("prune = %v\nwant    %v", got, want)
	}
}

func TestStampedObjects(t *testing.T) {
	// With prefix "p", only objects at p/<db>/<name> count.
	list := []ObjectInfo{
		{Key: "p/db/db-20261001-040000.dump.gpg", Size: 3},    // valid
		{Key: "p/readme.txt", Size: 1},                        // not stamped
		{Key: "p/eu/db/db-20261001-040000.dump.gpg", Size: 5}, // nested prefix, excluded
		{Key: "p/other/db-20261001-040000.dump.gpg", Size: 7}, // mismatched db folder, excluded
	}
	got := stampedObjects("p", list)
	if len(got) != 1 || got[0].DB != "db" || got[0].Size != 3 {
		t.Errorf("with prefix 'p': stampedObjects = %+v, want 1 object (db, size 3)", got)
	}

	// With empty prefix, only objects at <db>/<name> count.
	emptyList := []ObjectInfo{
		{Key: "db/db-20261001-040000.dump.gpg", Size: 4},  // valid
		{Key: "x/y/db-20261001-040000.dump.gpg", Size: 6}, // nested, excluded
	}
	got = stampedObjects("", emptyList)
	if len(got) != 1 || got[0].DB != "db" || got[0].Size != 4 {
		t.Errorf("with prefix '': stampedObjects = %+v, want 1 object (db, size 4)", got)
	}
}
