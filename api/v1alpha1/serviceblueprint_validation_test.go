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
	. "github.com/onsi/ginkgo/v2"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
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
				set(map[string]any{"x": map[string]any{"type": "array"}}, "spec", "parameters")),
			Entry("11 parameter without type", "spec.parameters.x.type",
				set(map[string]any{"x": map[string]any{"minimum": int64(1)}}, "spec", "parameters")),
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
