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
	"strings"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

const blueprintBase = `
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ServiceBlueprint
metadata:
  name: case
spec:
  target:
    apiVersion: apps.example.com/v1alpha1
    kind: EchoService
  eligibility:
    plans: [free]
  defaultEnablement: optIn
  readiness:
    condition: Ready
`

const blueprintFull = `
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ServiceBlueprint
metadata:
  name: case
spec:
  target:
    apiVersion: apps.example.com/v1alpha1
    kind: EchoService
  dependsOn: []
  eligibility:
    plans: [free, subscription]
    tenantSelector:
      matchLabels:
        beta: "true"
  defaultEnablement: optOut
  parameters:
    maxConnections:
      type: integer
      default: 100
      minimum: 1
      maximum: 1000
  valueMapping:
    replicaCount: plan.replicas
  readiness:
    condition: Ready
  ingress:
    - path: /echo
      pathType: PathPrefix
      servicePort: 8080
`

func blueprintFrom(base string, muts ...mutation) *unstructured.Unstructured {
	return build(fromYAML(base), muts...)
}

func ingressEntry(path, pathType string, port int64) map[string]any {
	return map[string]any{"path": path, "pathType": pathType, "servicePort": port}
}

var _ = Describe("ServiceBlueprint validation", func() {
	Context("valid objects", func() {
		It("accepts a minimal blueprint", func() {
			expectValid(blueprintFrom(blueprintBase))
		})

		It("accepts a blueprint with selector, parameters, valueMapping and ingress", func() {
			expectValid(blueprintFrom(blueprintFull))
		})
	})

	Context("ingress pathType", func() {
		DescribeTable("accepts the Gateway API match types",
			func(pathType string) {
				expectValid(blueprintFrom(blueprintBase,
					set([]any{ingressEntry("/echo", pathType, 8080)}, "spec", "ingress")))
			},
			Entry("Exact", "Exact"),
			Entry("PathPrefix", "PathPrefix"),
			Entry("RegularExpression", "RegularExpression"),
		)
	})

	Context("invalid objects", func() {
		DescribeTable("are rejected and name the offending field",
			func(field string, m mutation) {
				expectInvalid(blueprintFrom(blueprintBase, m), field)
			},
			Entry("1 missing target.apiVersion", "spec.target.apiVersion", remove("spec", "target", "apiVersion")),
			Entry("2 missing target.kind", "spec.target.kind", remove("spec", "target", "kind")),
			Entry("3 lower-camel target.kind", "spec.target.kind", set("echoService", "spec", "target", "kind")),
			Entry("4 missing eligibility", "spec.eligibility", remove("spec", "eligibility")),
			Entry("5 empty eligibility.plans", "spec.eligibility.plans", set([]any{}, "spec", "eligibility", "plans")),
			Entry("6 unknown plan", "spec.eligibility.plans", set([]any{"enterprise"}, "spec", "eligibility", "plans")),
			Entry("7 duplicate plans", "spec.eligibility.plans", set([]any{"free", "free"}, "spec", "eligibility", "plans")),
			Entry("8 missing defaultEnablement", "spec.defaultEnablement", remove("spec", "defaultEnablement")),
			Entry("9 unknown defaultEnablement", "spec.defaultEnablement", set("optin", "spec", "defaultEnablement")),
			Entry("10 unknown parameter type", "spec.parameters.x.type",
				set(map[string]any{"x": map[string]any{keyType: "array"}}, "spec", "parameters")),
			Entry("11 parameter without type", "spec.parameters.x.type",
				set(map[string]any{"x": map[string]any{keyMinimum: int64(1)}}, "spec", "parameters")),
			Entry("12 missing readiness.condition", "spec.readiness.condition", remove("spec", "readiness", "condition")),
			Entry("13 duplicate dependsOn", "spec.dependsOn", set([]any{"a", "a"}, "spec", "dependsOn")),
			Entry("14 unknown ingress pathType", "spec.ingress[0].pathType",
				set([]any{ingressEntry("/echo", "Regex", 8080)}, "spec", "ingress")),
			Entry("14b legacy pathType Prefix", "spec.ingress[0].pathType",
				set([]any{ingressEntry("/echo", "Prefix", 8080)}, "spec", "ingress")),
			Entry("14c legacy pathType ImplementationSpecific", "spec.ingress[0].pathType",
				set([]any{ingressEntry("/echo", "ImplementationSpecific", 8080)}, "spec", "ingress")),
			Entry("15 ingress servicePort 0", "spec.ingress[0].servicePort",
				set([]any{ingressEntry("/echo", "PathPrefix", 0)}, "spec", "ingress")),
			Entry("16 ingress servicePort 70000", "spec.ingress[0].servicePort",
				set([]any{ingressEntry("/echo", "PathPrefix", 70000)}, "spec", "ingress")),
			Entry("17 ingress path without leading slash", "spec.ingress[0].path",
				set([]any{ingressEntry("echo", "PathPrefix", 8080)}, "spec", "ingress")),
			Entry("18 duplicate ingress paths", "spec.ingress",
				set([]any{ingressEntry("/echo", "PathPrefix", 8080), ingressEntry("/echo", "Exact", 9090)}, "spec", "ingress")),
		)
	})
})

const (
	keyType    = "type"
	keyMinimum = "minimum"
	keyMaximum = "maximum"
)

const decision41Message = "metadata.name must be lowercase segments joined by single '-', " +
	"each starting with a letter, at most 63 characters (ADR 0001 decision 41)"

func parameters(spec map[string]any) mutation {
	return set(spec, "spec", "parameters")
}

var _ = Describe("ServiceBlueprint schema rules (milestone 7)", func() {
	DescribeTable("decision 41 accepts names whose segments start with a letter",
		func(name string) {
			expectValid(blueprintFrom(blueprintBase, set(name, "metadata", "name")))
		},
		Entry("video-calls", "video-calls"),
		Entry("s3-proxy", "s3-proxy"),
		Entry("realtime-gateway", "realtime-gateway"),
		Entry("e2e-cycle-a", "e2e-cycle-a"),
		Entry("63 characters", "a"+strings.Repeat("b1", 31)),
	)

	DescribeTable("decision 41 denies every other name",
		func(name string) {
			expectInvalid(blueprintFrom(blueprintBase, set(name, "metadata", "name")), decision41Message)
		},
		Entry("video.calls", "video.calls"),
		Entry("video--calls", "video--calls"),
		Entry("-video", "-video"),
		Entry("video-", "video-"),
		Entry("video-2", "video-2"),
		Entry("2video", "2video"),
		Entry("2fa-login", "2fa-login"),
		Entry("64 characters", "a"+strings.Repeat("b", 63)),
	)

	It("applies decision 41 to a name made from generateName", func() {
		obj := blueprintFrom(blueprintBase, remove("metadata", "name"), set("gen-2", "metadata", "generateName"))
		expectInvalid(obj, decision41Message)
	})

	It("checks Video-Calls, which the API server's own name check rejects first", func() {
		err := k8sClient.Create(ctx, blueprintFrom(blueprintBase, set("Video-Calls", "metadata", "name")), client.DryRunAll)
		Expect(apierrors.IsInvalid(err)).To(BeTrue(), "expected an Invalid error, got: %v", err)
	})

	DescribeTable("dependsOn items match decision 41",
		func(item string) {
			expectInvalid(blueprintFrom(blueprintBase, set([]any{item}, "spec", "dependsOn")), "spec.dependsOn[0]")
		},
		Entry("Auth", "Auth"),
		Entry("video.calls", "video.calls"),
		Entry("video-2", "video-2"),
		Entry("64 characters", strings.Repeat("a", 64)),
	)

	It("accepts a dependsOn name that doesn't exist yet", func() {
		expectValid(blueprintFrom(blueprintBase, set([]any{"not-registered"}, "spec", "dependsOn")))
	})

	It("denies a blueprint that depends on itself", func() {
		expectInvalid(blueprintFrom(blueprintBase, set([]any{"other", "case"}, "spec", "dependsOn")),
			"spec.dependsOn must not list the blueprint itself")
	})

	DescribeTable("parameter names are letters and digits starting with a letter",
		func(name string, valid bool) {
			obj := blueprintFrom(blueprintBase, parameters(map[string]any{name: map[string]any{keyType: "string"}}))
			if valid {
				expectValid(obj)
				return
			}
			expectInvalid(obj, "parameter names are letters and digits starting with a letter, so valueMapping can reference them")
		},
		Entry("maxParticipants", "maxParticipants", true),
		Entry("v2", "v2", true),
		Entry("a dot", "max.participants", false),
		Entry("a hyphen", "max-participants", false),
		Entry("a leading digit", "2max", false),
		Entry("64 characters", strings.Repeat("a", 64), false),
	)

	DescribeTable("parameter bounds",
		func(spec map[string]any, message string) {
			obj := blueprintFrom(blueprintBase, parameters(map[string]any{"p": spec}))
			if message == "" {
				expectValid(obj)
				return
			}
			expectInvalid(obj, message)
		},
		Entry("minimum equal to maximum", map[string]any{keyType: "integer", keyMinimum: int64(5), keyMaximum: int64(5)}, ""),
		Entry("bounds on a number", map[string]any{keyType: "number", keyMinimum: int64(0), keyMaximum: int64(1)}, ""),
		Entry("minimum above maximum", map[string]any{keyType: "integer", keyMinimum: int64(6), keyMaximum: int64(5)},
			"spec.parameters[p]: Invalid value: minimum must be less than or equal to maximum"),
		Entry("minimum on a string", map[string]any{keyType: "string", keyMinimum: int64(1)},
			"minimum and maximum apply only to integer and number parameters"),
		Entry("maximum on a boolean", map[string]any{keyType: "boolean", keyMaximum: int64(1)},
			"minimum and maximum apply only to integer and number parameters"),
	)

	DescribeTable("readiness.condition has the shape of a condition type",
		func(condition string, valid bool) {
			obj := blueprintFrom(blueprintBase, set(condition, "spec", "readiness", "condition"))
			if valid {
				expectValid(obj)
				return
			}
			expectInvalid(obj, "spec.readiness.condition")
		},
		Entry("Ready", "Ready", true),
		Entry("a prefixed type", "example.com/Available", true),
		Entry("a space", "Is Ready", false),
		Entry("a trailing dot", "Ready.", false),
		Entry("317 characters", strings.Repeat("a", 317), false),
	)

	DescribeTable("target.apiVersion is group/version or a core version",
		func(apiVersion string, valid bool) {
			obj := blueprintFrom(blueprintBase, set(apiVersion, "spec", "target", "apiVersion"))
			if valid {
				expectValid(obj)
				return
			}
			expectInvalid(obj, "spec.target.apiVersion")
		},
		Entry("apps.example.com/v1alpha1", "apps.example.com/v1alpha1", true),
		Entry("v1", "v1", true),
		Entry("example.test/v2beta3", "example.test/v2beta3", true),
		Entry("no version", "apps.example.com", false),
		Entry("an uppercase group", "Apps.example.com/v1", false),
		Entry("a bad version", "apps.example.com/version1", false),
		Entry("two slashes", "a/b/v1", false),
	)
})
