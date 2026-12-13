/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

// Package config loads the tenant operator's configuration file: the root domain, the plan table
// (ADR 0001 decision 6) and the kinds whose Ready condition counts for readiness (decision 34).
package config

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"

	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/util/validation"
	"sigs.k8s.io/yaml"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// DefaultRootDomain is the root domain when neither the file nor a flag sets one.
const DefaultRootDomain = "127.0.0.1.nip.io"

// Plans maps a plan to its values. Values are JSON-typed: int64, float64, string, bool,
// map[string]any and []any.
type Plans map[tlmv1alpha1.Plan]map[string]any

// Config is the content of the configuration file.
type Config struct {
	RootDomain string
	Plans      Plans
	// ReadinessKinds lists the kinds, besides Deployment and StatefulSet, whose Ready condition counts.
	ReadinessKinds []schema.GroupKind
}

type fileFormat struct {
	RootDomain     string                    `json:"rootDomain"`
	Plans          map[string]map[string]any `json:"plans"`
	ReadinessKinds []struct {
		Group string `json:"group"`
		Kind  string `json:"kind"`
	} `json:"readinessKinds"`
}

// Options are the operator's flags.
type Options struct {
	ConfigFile string
	// RootDomain overrides the file's rootDomain when set (flag --root-domain or env TLM_ROOT_DOMAIN).
	RootDomain       string
	GatewayName      string
	GatewayNamespace string
	GatewayListener  string
}

// Load reads the configuration file and applies the overrides in o.
func (o Options) Load() (Config, error) {
	data, err := os.ReadFile(o.ConfigFile)
	if err != nil {
		return Config{}, fmt.Errorf("reading config file: %w", err)
	}
	c, err := decode(data)
	if err != nil {
		return Config{}, err
	}
	if o.RootDomain != "" {
		c.RootDomain = o.RootDomain
	}
	return c, c.Validate()
}

// LoadFile reads and validates the configuration file at path.
func LoadFile(path string) (Config, error) {
	return Options{ConfigFile: path}.Load()
}

// Parse decodes and validates the YAML configuration. Integral numbers become int64 and others float64.
func Parse(data []byte) (Config, error) {
	c, err := decode(data)
	if err != nil {
		return Config{}, err
	}
	return c, c.Validate()
}

func decode(data []byte) (Config, error) {
	js, err := yaml.YAMLToJSON(data)
	if err != nil {
		return Config{}, fmt.Errorf("parsing config: %w", err)
	}
	dec := json.NewDecoder(bytes.NewReader(js))
	dec.UseNumber()
	dec.DisallowUnknownFields()
	var f fileFormat
	if err := dec.Decode(&f); err != nil {
		return Config{}, fmt.Errorf("parsing config: %w", err)
	}

	c := Config{RootDomain: f.RootDomain, Plans: Plans{}}
	if c.RootDomain == "" {
		c.RootDomain = DefaultRootDomain
	}
	for plan, values := range f.Plans {
		c.Plans[tlmv1alpha1.Plan(plan)] = normalize(values).(map[string]any)
	}
	for _, rk := range f.ReadinessKinds {
		c.ReadinessKinds = append(c.ReadinessKinds, schema.GroupKind{Group: rk.Group, Kind: rk.Kind})
	}
	return c, nil
}

// Normalize converts json.Number values, at any depth, to int64 when integral and float64 otherwise.
func Normalize(v any) any { return normalize(v) }

func normalize(v any) any {
	switch t := v.(type) {
	case json.Number:
		if i, err := t.Int64(); err == nil {
			return i
		}
		f, _ := t.Float64()
		return f
	case map[string]any:
		out := make(map[string]any, len(t))
		for k, e := range t {
			out[k] = normalize(e)
		}
		return out
	case []any:
		out := make([]any, len(t))
		for i, e := range t {
			out[i] = normalize(e)
		}
		return out
	default:
		return v
	}
}

// maxHostLength is the longest DNS name; the longest subdomain is a 63-character label.
const maxHostLength = 253

// Validate checks that both plans exist, the root domain is a DNS name, a 63-character subdomain
// still fits, and every readiness kind names a kind.
func (c Config) Validate() error {
	var errs []error
	for _, p := range []tlmv1alpha1.Plan{tlmv1alpha1.PlanFree, tlmv1alpha1.PlanSubscription} {
		if _, ok := c.Plans[p]; !ok {
			errs = append(errs, fmt.Errorf("plans: missing plan %q", p))
		}
	}
	for p := range c.Plans {
		if p != tlmv1alpha1.PlanFree && p != tlmv1alpha1.PlanSubscription {
			errs = append(errs, fmt.Errorf("plans: unknown plan %q", p))
		}
	}
	for _, msg := range validation.IsDNS1123Subdomain(c.RootDomain) {
		errs = append(errs, fmt.Errorf("rootDomain %q: %s", c.RootDomain, msg))
	}
	if n := validation.DNS1123LabelMaxLength + 1 + len(c.RootDomain); n > maxHostLength {
		errs = append(errs, fmt.Errorf("rootDomain %q: a 63-character subdomain gives a %d-character host, over %d", c.RootDomain, n, maxHostLength))
	}
	for i, gk := range c.ReadinessKinds {
		if gk.Kind == "" {
			errs = append(errs, fmt.Errorf("readinessKinds[%d]: kind is required", i))
		}
	}
	return errors.Join(errs...)
}
