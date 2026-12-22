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

package v1alpha1_test

import (
	"math/rand/v2"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"unicode"

	"sigs.k8s.io/yaml"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

func TestServiceReadyConditionType(t *testing.T) {
	tests := []struct {
		blueprint string
		want      string
	}{
		{"auth", "AuthServiceReady"},
		{nameVideoCalls, "VideoCallsServiceReady"},
		{"realtime-gateway", "RealtimeGatewayServiceReady"},
		{"redis.cache", "RedisCacheServiceReady"},
		{"2fa-login", "2faLoginServiceReady"},
		{"a--b", "ABServiceReady"},
		{"auth.", "AuthServiceReady"},
		{"", "ServiceReady"},
	}
	for _, tt := range tests {
		t.Run(tt.blueprint, func(t *testing.T) {
			if got := tlmv1alpha1.ServiceReadyConditionType(tt.blueprint); got != tt.want {
				t.Errorf("ServiceReadyConditionType(%q) = %q, want %q", tt.blueprint, got, tt.want)
			}
		})
	}
}

const nameVideoCalls = "video-calls"

// blueprintNamePattern is the ServiceBlueprint name pattern. TestBlueprintNamePatternMatchesCRD proves that
// the CRD rule uses this exact string.
const blueprintNamePattern = `^[a-z][a-z0-9]*(-[a-z][a-z0-9]*)*$`

var blueprintName = regexp.MustCompile(blueprintNamePattern)

// nameFromServiceReadyCondition inverts ServiceReadyConditionType for names that match that pattern:
// drop the suffix, put '-' before every capital but the first, and lowercase.
func nameFromServiceReadyCondition(conditionType string) string {
	prefix := strings.TrimSuffix(conditionType, "ServiceReady")
	var b strings.Builder
	for i, r := range prefix {
		if unicode.IsUpper(r) {
			if i > 0 {
				b.WriteByte('-')
			}
			r = unicode.ToLower(r)
		}
		b.WriteRune(r)
	}
	return b.String()
}

func TestBlueprintNamePatternMatchesCRD(t *testing.T) {
	data, err := os.ReadFile(filepath.Join("..", "..", "config", "crd", "bases", "tlm.quantaspace.com_serviceblueprints.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	var crd struct {
		Spec struct {
			Versions []struct {
				Schema struct {
					OpenAPIV3Schema struct {
						Validations []struct {
							Rule string `json:"rule"`
						} `json:"x-kubernetes-validations"`
						Properties struct {
							Spec struct {
								Properties struct {
									DependsOn struct {
										Items struct {
											Pattern   string `json:"pattern"`
											MaxLength int    `json:"maxLength"`
										} `json:"items"`
									} `json:"dependsOn"`
								} `json:"properties"`
							} `json:"spec"`
						} `json:"properties"`
					} `json:"openAPIV3Schema"`
				} `json:"schema"`
			} `json:"versions"`
		} `json:"spec"`
	}
	if err := yaml.Unmarshal(data, &crd); err != nil {
		t.Fatal(err)
	}
	schema := crd.Spec.Versions[0].Schema.OpenAPIV3Schema
	if items := schema.Properties.Spec.Properties.DependsOn.Items; items.Pattern != blueprintNamePattern || items.MaxLength != 63 {
		t.Errorf("spec.dependsOn items: pattern %q, maxLength %d; want %q and 63", items.Pattern, items.MaxLength, blueprintNamePattern)
	}
	want := "self.metadata.name.size() <= 63 && self.metadata.name.matches('" + blueprintNamePattern + "')"
	for _, v := range schema.Validations {
		if v.Rule == want {
			return
		}
	}
	t.Fatalf("no root rule %q in the ServiceBlueprint CRD", want)
}

// randomBlueprintName builds a name that matches the pattern by construction, with 1 to 63 characters.
func randomBlueprintName(r *rand.Rand) string {
	const letters = "abcdefghijklmnopqrstuvwxyz"
	const alnum = letters + "0123456789"
	limit := 1 + r.IntN(63)
	var b strings.Builder
	b.WriteByte(letters[r.IntN(len(letters))])
	for b.Len() < limit {
		if b.Len()+2 <= limit && r.IntN(4) == 0 {
			b.WriteByte('-')
			b.WriteByte(letters[r.IntN(len(letters))])
			continue
		}
		b.WriteByte(alnum[r.IntN(len(alnum))])
	}
	return b.String()
}

func TestServiceReadyConditionType_Decision41(t *testing.T) {
	t.Run("the pattern rejects one member of each collision pair", func(t *testing.T) {
		pairs := []struct{ rejected, accepted string }{
			{"video.calls", nameVideoCalls},
			{"video--calls", nameVideoCalls},
			{"video-2", "video2"},
		}
		for _, p := range pairs {
			if a, b := tlmv1alpha1.ServiceReadyConditionType(p.rejected), tlmv1alpha1.ServiceReadyConditionType(p.accepted); a != b {
				t.Errorf("%q and %q map to %q and %q; the pair is no collision", p.rejected, p.accepted, a, b)
			}
			if blueprintName.MatchString(p.rejected) {
				t.Errorf("pattern accepts %q", p.rejected)
			}
			if !blueprintName.MatchString(p.accepted) {
				t.Errorf("pattern rejects %q", p.accepted)
			}
		}
	})

	t.Run("every accepted name round-trips through its condition type", func(t *testing.T) {
		r := rand.New(rand.NewPCG(41, 41))
		names := []string{"a", "auth", nameVideoCalls, "realtime-gateway", "s3-proxy", "a1-b2-c3", strings.Repeat("a", 63)}
		for len(names) < 5000 {
			names = append(names, randomBlueprintName(r))
		}
		lengths := map[int]bool{}
		multiSegment := 0
		for _, name := range names {
			if !blueprintName.MatchString(name) || len(name) > 63 {
				t.Fatalf("generator produced %q, which the pattern rejects", name)
			}
			lengths[len(name)] = true
			if strings.Contains(name, "-") {
				multiSegment++
			}
			if got := nameFromServiceReadyCondition(tlmv1alpha1.ServiceReadyConditionType(name)); got != name {
				t.Errorf("%q round-trips to %q", name, got)
			}
		}
		if len(lengths) != 63 || multiSegment < 1000 {
			t.Fatalf("generated set is too narrow: %d distinct lengths, %d multi-segment names", len(lengths), multiSegment)
		}
		t.Logf("checked %d names, lengths 1 to 63, %d with several segments", len(names), multiSegment)
	})
}
