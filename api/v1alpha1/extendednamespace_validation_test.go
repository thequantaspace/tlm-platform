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

	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const extendedNamespaceBase = `
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ExtendedNamespace
metadata:
  name: case
spec:
  tenantName: example
  plan: subscription
  services: [echo]
`

func extendedNamespaceWithName(name string, muts ...mutation) *unstructured.Unstructured {
	return build(fromYAML(extendedNamespaceBase), append([]mutation{set(name, "metadata", "name")}, muts...)...)
}

var _ = Describe("ExtendedNamespace validation", func() {
	Context("valid objects", func() {
		It("accepts the base object", func() {
			expectValid(extendedNamespaceWithName("base"))
		})

		It("accepts an object without services", func() {
			expectValid(extendedNamespaceWithName("no-services", remove("spec", "services")))
		})

		It("accepts a status update with a Ready condition", func() {
			createForReal(extendedNamespaceWithName("ready"))

			ns := &tlmv1alpha1.ExtendedNamespace{}
			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: "ready"}, ns)).To(Succeed())
			meta.SetStatusCondition(&ns.Status.Conditions, metav1.Condition{
				Type:    tlmv1alpha1.ExtendedNamespaceConditionReady,
				Status:  metav1.ConditionTrue,
				Reason:  "Provisioned",
				Message: "namespace is ready",
			})
			Expect(k8sClient.Status().Update(ctx, ns)).To(Succeed())

			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: "ready"}, ns)).To(Succeed())
			Expect(meta.IsStatusConditionTrue(ns.Status.Conditions, tlmv1alpha1.ExtendedNamespaceConditionReady)).To(BeTrue())
		})
	})

	Context("invalid objects", func() {
		DescribeTable("are rejected and name the offending field",
			func(field string, m mutation) {
				expectInvalid(extendedNamespaceWithName("invalid", m), field)
			},
			Entry("1 missing tenantName", "spec.tenantName", remove("spec", "tenantName")),
			Entry("2 uppercase tenantName", "spec.tenantName", set("Acme", "spec", "tenantName")),
			Entry("3 57-character tenantName", "spec.tenantName", set(strings.Repeat("a", 57), "spec", "tenantName")),
			Entry("4 missing plan", "spec.plan", remove("spec", "plan")),
			Entry("5 unknown plan", "spec.plan", set("gold", "spec", "plan")),
			Entry("6 empty service name", "spec.services[0]", set([]any{""}, "spec", "services")),
			Entry("7 duplicate services", "spec.services", set([]any{"a", "a"}, "spec", "services")),
		)
	})
})
