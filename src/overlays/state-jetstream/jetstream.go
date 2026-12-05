/*
Copyright 2022 The Dapr Authors
Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at
    http://www.apache.org/licenses/LICENSE-2.0
Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.

MaksIT lab overlay (homelab): create-if-absent for JetStream KV on Init.
Replicas/storage apply only when creating a missing bucket; existing buckets are not resized.
*/

package jetstream

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"reflect"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	jsoniter "github.com/json-iterator/go"
	"github.com/nats-io/nats.go"
	"github.com/nats-io/nkeys"

	"github.com/dapr/components-contrib/metadata"
	"github.com/dapr/components-contrib/state"
	"github.com/dapr/components-contrib/state/utils"
	"github.com/dapr/kit/logger"
	kitmd "github.com/dapr/kit/metadata"
)

// StateStore is a nats jetstream KV state store.
type StateStore struct {
	state.BulkStore

	nc        *nats.Conn
	json      jsoniter.API
	bucket    nats.KeyValue
	logger    logger.Logger
	closed    atomic.Bool
	stopSweep context.CancelFunc
	sweepDone chan struct{}
}

type jetstreamMetadata struct {
	Name     string
	NatsURL  string
	Jwt      string
	SeedKey  string
	Bucket   string
	Replicas int    // apply only on create-if-absent
	Storage  string // file (default) | memory — apply only on create-if-absent
}

// NewJetstreamStateStore returns a new nats jetstream KV state store.
func NewJetstreamStateStore(logger logger.Logger) state.Store {
	s := &StateStore{
		json:   jsoniter.ConfigFastest,
		logger: logger,
	}
	s.BulkStore = state.NewDefaultBulkStore(s)

	return s
}

// Init does parse metadata and establishes connection to nats broker.
func (js *StateStore) Init(_ context.Context, metadata state.Metadata) error {
	meta, err := js.getMetadata(metadata)
	if err != nil {
		return err
	}

	var opts []nats.Option
	opts = append(opts, nats.Name(meta.Name))

	// Set nats.UserJWT options when jwt and seed key is provided.
	if meta.Jwt != "" && meta.SeedKey != "" {
		opts = append(opts, nats.UserJWT(func() (string, error) {
			return meta.Jwt, nil
		}, func(nonce []byte) ([]byte, error) {
			return sigHandler(meta.SeedKey, nonce)
		}))
	}

	js.nc, err = nats.Connect(meta.NatsURL, opts...)
	if err != nil {
		return err
	}

	jsc, err := js.nc.JetStream()
	if err != nil {
		return err
	}

	js.bucket, err = jsc.KeyValue(meta.Bucket)
	if err != nil && isBucketNotFound(err) {
		replicas := meta.Replicas
		if replicas < 1 {
			replicas = 1
		}
		storage := nats.FileStorage
		if strings.EqualFold(meta.Storage, "memory") {
			storage = nats.MemoryStorage
		}
		js.logger.Infof("JetStream KV bucket %q not found; creating (replicas=%d storage=%s)", meta.Bucket, replicas, storage)
		js.bucket, err = jsc.CreateKeyValue(&nats.KeyValueConfig{
			Bucket:   meta.Bucket,
			Replicas: replicas,
			Storage:  storage,
		})
		if err != nil {
			// Concurrent sidecar create: another replica may have won the race.
			if kv, kvErr := jsc.KeyValue(meta.Bucket); kvErr == nil {
				js.bucket = kv
				err = nil
			}
		}
	}
	if err != nil {
		return err
	}

	ctx, cancel := context.WithCancel(context.Background())
	js.stopSweep = cancel
	js.sweepDone = make(chan struct{})
	go js.sweepExpired(ctx)
	return nil
}

func isBucketNotFound(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, nats.ErrBucketNotFound) {
		return true
	}
	if err == nats.ErrBucketNotFound {
		return true
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "bucket not found") || strings.Contains(msg, "stream not found")
}

func (js *StateStore) Features() []state.Feature {
	return []state.Feature{state.FeatureETag, state.FeatureTTL}
}

// Non-TTL values keep the upstream format. A prefix outside JSON identifies
// expiring records, followed by the TTL in nanoseconds and the original bytes.
// Use the broker commit time as the start of the lifetime on every replica.
const expiryPrefix = "\xffDaprJS-TTL1\x00"

func unpack(entry nats.KeyValueEntry) ([]byte, time.Time) {
	data := entry.Value()
	if len(data) < len(expiryPrefix)+8 || !bytes.HasPrefix(data, []byte(expiryPrefix)) {
		return data, time.Time{}
	}
	ttl := time.Duration(binary.BigEndian.Uint64(data[len(expiryPrefix):]))
	payload := data[len(expiryPrefix)+8:]
	if ttl == 0 { // escaped non-expiring binary value
		return payload, time.Time{}
	}
	return payload, entry.Created().Add(ttl)
}

func (js *StateStore) Get(ctx context.Context, req *state.GetRequest) (*state.GetResponse, error) {
	entry, err := js.bucket.Get(escape(req.Key))
	if errors.Is(err, nats.ErrKeyNotFound) || errors.Is(err, nats.ErrKeyDeleted) {
		return &state.GetResponse{}, nil
	}
	if err != nil {
		return nil, err
	}
	data, expiry := unpack(entry)
	if !expiry.IsZero() && !time.Now().Before(expiry) {
		return &state.GetResponse{}, nil
	}
	etag := strconv.FormatUint(entry.Revision(), 10)
	resp := &state.GetResponse{Data: data, ETag: &etag}
	if !expiry.IsZero() {
		resp.Metadata = map[string]string{state.GetRespMetaKeyTTLExpireTime: expiry.UTC().Format(time.RFC3339Nano)}
	}
	return resp, nil
}

func revision(etag string) (uint64, error) {
	rev, err := strconv.ParseUint(etag, 10, 64)
	if err != nil || rev == 0 {
		return 0, state.NewETagError(state.ETagInvalid, errors.New("expected a positive JetStream revision"))
	}
	return rev, nil
}

// Until the next sweep an expired value still has a broker revision. Reject
// that logical miss before a conditional mutation; the broker compares the
// revision again when committing, so an intervening write always wins.
func (js *StateStore) liveRevision(key, etag string) (uint64, error) {
	rev, err := revision(etag)
	if err != nil {
		return 0, err
	}
	entry, err := js.bucket.Get(key)
	if errors.Is(err, nats.ErrKeyNotFound) || errors.Is(err, nats.ErrKeyDeleted) {
		return 0, state.NewETagError(state.ETagMismatch, err)
	}
	if err != nil {
		return 0, err
	}
	_, expiry := unpack(entry)
	if entry.Revision() != rev || (!expiry.IsZero() && !time.Now().Before(expiry)) {
		return 0, state.NewETagError(state.ETagMismatch, errors.New("revision is stale or expired"))
	}
	return rev, nil
}

func conditionError(err error) error {
	if errors.Is(err, nats.ErrKeyExists) {
		return state.NewETagError(state.ETagMismatch, err)
	}
	return err
}

func (js *StateStore) Set(ctx context.Context, req *state.SetRequest) error {
	data, err := utils.Marshal(req.Value, js.json.Marshal)
	if err != nil {
		return err
	}
	ttl, hasTTL, err := metadata.TryGetTTL(req.Metadata)
	if err != nil {
		return err
	}
	if hasTTL && ttl <= 0 {
		return errors.New("JetStream TTL must be positive")
	}
	if hasTTL || bytes.HasPrefix(data, []byte(expiryPrefix)) {
		header := binary.BigEndian.AppendUint64([]byte(expiryPrefix), uint64(ttl))
		data = append(header, data...)
	}
	key := escape(req.Key)
	if req.HasETag() && req.Options.Concurrency != state.LastWrite {
		rev, err := js.liveRevision(key, *req.ETag)
		if err != nil {
			return err
		}
		_, err = js.bucket.Update(key, data, rev)
		return conditionError(err)
	}
	if req.Options.Concurrency == state.FirstWrite && !req.HasETag() {
		_, err = js.bucket.Create(key, data)
		if errors.Is(err, nats.ErrKeyExists) {
			// An expired revision is logically absent even before the next sweep.
			entry, readErr := js.bucket.Get(key)
			if readErr == nil {
				_, expiry := unpack(entry)
				if !expiry.IsZero() && !time.Now().Before(expiry) {
					_, err = js.bucket.Update(key, data, entry.Revision())
				}
			}
		}
		return conditionError(err)
	}
	_, err = js.bucket.Put(key, data)
	return err
}

func (js *StateStore) Delete(ctx context.Context, req *state.DeleteRequest) error {
	if req.HasETag() && req.Options.Concurrency != state.LastWrite {
		rev, err := js.liveRevision(escape(req.Key), *req.ETag)
		if err != nil {
			return err
		}
		return conditionError(js.bucket.Purge(escape(req.Key), nats.LastRevision(rev)))
	}
	return js.bucket.Delete(escape(req.Key))
}

// NATS 2.10 supports bucket-wide expiry only. Periodically inspect the latest
// live revisions; a conditional purge cannot remove a concurrently renewed key.
// WatchAll sends nil after its initial snapshot (including for empty buckets).
func (js *StateStore) sweepExpired(ctx context.Context) {
	defer close(js.sweepDone)
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		if err := js.sweepSnapshot(ctx); err != nil && ctx.Err() == nil {
			js.logger.Warnf("JetStream TTL cleanup: %v", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (js *StateStore) sweepSnapshot(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	watcher, err := js.bucket.WatchAll(nats.IgnoreDeletes(), nats.Context(ctx))
	if err != nil {
		return err
	}
	defer watcher.Stop()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case entry := <-watcher.Updates():
			if entry == nil {
				return nil
			}
			_, expiry := unpack(entry)
			if !expiry.IsZero() && !time.Now().Before(expiry) {
				err := js.bucket.Purge(entry.Key(), nats.LastRevision(entry.Revision()))
				if err != nil && !errors.Is(err, nats.ErrKeyExists) {
					return err
				}
			}
		}
	}
}

func (js *StateStore) getMetadata(meta state.Metadata) (jetstreamMetadata, error) {
	var m jetstreamMetadata
	err := kitmd.DecodeMetadata(meta.Properties, &m)
	if err != nil {
		return jetstreamMetadata{}, err
	}

	if m.NatsURL == "" {
		return jetstreamMetadata{}, errors.New("missing nats URL")
	}

	if m.Jwt != "" && m.SeedKey == "" {
		return jetstreamMetadata{}, errors.New("missing seed key")
	}

	if m.Jwt == "" && m.SeedKey != "" {
		return jetstreamMetadata{}, errors.New("missing jwt")
	}

	if m.Name == "" {
		m.Name = "dapr.io - statestore.jetstream"
	}

	if m.Bucket == "" {
		return jetstreamMetadata{}, errors.New("missing bucket")
	}

	return m, nil
}

// Handle nats signature request for challenge response authentication.
func sigHandler(seedKey string, nonce []byte) ([]byte, error) {
	kp, err := nkeys.FromSeed([]byte(seedKey))
	if err != nil {
		return nil, err
	}
	// Wipe our key on exit.
	defer kp.Wipe()

	sig, _ := kp.Sign(nonce)

	return sig, nil
}

// Escape dapr keys, because || is forbidden.
func escape(key string) string {
	return strings.ReplaceAll(key, "||", ".")
}

func (js *StateStore) GetComponentMetadata() (metadataInfo metadata.MetadataMap) {
	metadataStruct := jetstreamMetadata{}
	_ = metadata.GetMetadataInfoFromStructType(reflect.TypeOf(metadataStruct), &metadataInfo, metadata.StateStoreType)

	return
}

func (js *StateStore) Close() error {
	if js.closed.CompareAndSwap(false, true) && js.nc != nil {
		if js.stopSweep != nil {
			js.stopSweep()
			<-js.sweepDone
		}
		js.nc.Close()
	}

	return nil
}
