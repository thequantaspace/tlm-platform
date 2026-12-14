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
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const statusTenantName = "status-sub"

const tenantBase = `
apiVersion: tlm.quantaspace.com/v1alpha1
kind: Tenant
metadata:
  name: case
spec:
  displayName: Case
  subdomain: case
  admin:
    firstName: Ada
    lastName: Lovelace
    email: ada@example.com
`

func tenantWithName(name string, muts ...mutation) *unstructured.Unstructured {
	return build(fromYAML(tenantBase), append([]mutation{set(name, "metadata", "name")}, muts...)...)
}

var _ = Describe("Tenant validation", func() {
	Context("valid objects", func() {
		It("defaults plan to free when it is omitted", func() {
			createForReal(tenantWithName("default-plan"))

			got := &tlmv1alpha1.Tenant{}
			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: "default-plan"}, got)).To(Succeed())
			Expect(got.Spec.Plan).To(Equal(tlmv1alpha1.PlanFree))
		})

		It("leaves enabled unset on a feature created without it", func() {
			createForReal(tenantWithName("feature-no-enabled", set(
				map[string]any{"x": map[string]any{}}, "spec", "features")))

			got := &tlmv1alpha1.Tenant{}
			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: "feature-no-enabled"}, got)).To(Succeed())
			Expect(got.Spec.Features).To(HaveKey("x"))
			Expect(got.Spec.Features["x"].Enabled).To(BeNil())
		})

		It("accepts a subdomain of 63 characters", func() {
			expectValid(tenantWithName("long-sub", set(strings.Repeat("a", 63), "spec", "subdomain")))
		})

		It("accepts a one-character subdomain", func() {
			expectValid(tenantWithName("short-sub", set("a", "spec", "subdomain")))
		})

		It("round-trips free-form feature parameters unchanged", func() {
			params := map[string]any{
				"nested":     map[string]any{"deep": []any{"a", "b"}, "flag": true},
				"unknownKey": "value",
			}
			createForReal(tenantWithName("params", set(
				map[string]any{"x": map[string]any{"enabled": true, "parameters": params}},
				"spec", "features")))

			got := &unstructured.Unstructured{}
			got.SetGroupVersionKind(tlmv1alpha1.GroupVersion.WithKind("Tenant"))
			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: "params"}, got)).To(Succeed())
			stored, found, err := unstructured.NestedMap(got.Object, "spec", "features", "x", "parameters")
			Expect(err).NotTo(HaveOccurred())
			Expect(found).To(BeTrue())
			Expect(stored).To(Equal(params))
		})

		It("keeps status separate from spec through the status subresource", func() {
			createForReal(tenantWithName(statusTenantName))

			tenant := &tlmv1alpha1.Tenant{}
			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: statusTenantName}, tenant)).To(Succeed())
			tenant.Status.Phase = tlmv1alpha1.TenantPhaseReady
			meta.SetStatusCondition(&tenant.Status.Conditions, metav1.Condition{
				Type:    tlmv1alpha1.TenantConditionNamespaceReady,
				Status:  metav1.ConditionTrue,
				Reason:  "Created",
				Message: "namespace exists",
			})
			Expect(k8sClient.Status().Update(ctx, tenant)).To(Succeed())

			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: statusTenantName}, tenant)).To(Succeed())
			Expect(tenant.Status.Phase).To(Equal(tlmv1alpha1.TenantPhaseReady))
			Expect(meta.IsStatusConditionTrue(tenant.Status.Conditions, tlmv1alpha1.TenantConditionNamespaceReady)).To(BeTrue())

			tenant.Spec.DisplayName = "Renamed"
			Expect(k8sClient.Update(ctx, tenant)).To(Succeed())
			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: statusTenantName}, tenant)).To(Succeed())
			Expect(tenant.Spec.DisplayName).To(Equal("Renamed"))
			Expect(tenant.Status.Phase).To(Equal(tlmv1alpha1.TenantPhaseReady))
		})
	})

	Context("invalid objects", func() {
		DescribeTable("are rejected and name the offending field",
			func(field string, m mutation) {
				expectInvalid(tenantWithName("invalid", m), field)
			},
			Entry("1 missing displayName", "spec.displayName", remove("spec", "displayName")),
			Entry("2 empty displayName", "spec.displayName", set("", "spec", "displayName")),
			Entry("3 missing subdomain", "spec.subdomain", remove("spec", "subdomain")),
			Entry("4 uppercase subdomain", "spec.subdomain", set("Acme", "spec", "subdomain")),
			Entry("5 leading hyphen subdomain", "spec.subdomain", set("-acme", "spec", "subdomain")),
			Entry("6 dotted subdomain", "spec.subdomain", set("acme.corp", "spec", "subdomain")),
			Entry("7 64-character subdomain", "spec.subdomain", set(strings.Repeat("a", 64), "spec", "subdomain")),
			Entry("8 unknown plan", "spec.plan", set("enterprise", "spec", "plan")),
			Entry("9 missing admin", "spec.admin", remove("spec", "admin")),
			Entry("10 missing admin.email", "spec.admin.email", remove("spec", "admin", "email")),
			Entry("11 email without @", "spec.admin.email", set("not-an-email", "spec", "admin", "email")),
			Entry("12 email with display name", "spec.admin.email", set("Jane <jane@example.com>", "spec", "admin", "email")),
			Entry("13 empty admin.firstName", "spec.admin.firstName", set("", "spec", "admin", "firstName")),
			Entry("14 non-object parameters", "spec.features.x.parameters",
				set(map[string]any{"x": map[string]any{"parameters": "text"}}, "spec", "features")),
			Entry("15 non-boolean enabled", "spec.features.x.enabled",
				set(map[string]any{"x": map[string]any{"enabled": "yes"}}, "spec", "features")),
		)

		It("16 rejects an unknown status.phase on a status update", func() {
			createForReal(tenantWithName("bad-phase"))

			obj := &unstructured.Unstructured{}
			obj.SetGroupVersionKind(tlmv1alpha1.GroupVersion.WithKind("Tenant"))
			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: "bad-phase"}, obj)).To(Succeed())
			Expect(unstructured.SetNestedField(obj.Object, "Unknown", "status", "phase")).To(Succeed())

			err := k8sClient.Status().Update(ctx, obj)
			Expect(apierrors.IsInvalid(err)).To(BeTrue(), "expected an Invalid error, got: %v", err)
			Expect(err.Error()).To(ContainSubstring("status.phase"))
		})
	})
})

const tenantNameMessage = "metadata.name must be a DNS label of at most 56 characters, " +
	"so that tenant-<name> is a namespace name (ADR 0001 decision 10)"

var _ = Describe("Tenant schema rules (milestone 7)", func() {
	It("accepts a 56-character name", func() {
		expectValid(tenantWithName(strings.Repeat("a", 56)))
	})

	DescribeTable("denies a name that can't form tenant-<name>",
		func(name string) {
			expectInvalid(tenantWithName(name), tenantNameMessage)
		},
		Entry("57 characters", strings.Repeat("a", 57)),
		Entry("a dot", "acme.corp"),
	)

	Context("subdomain", func() {
		var stored *unstructured.Unstructured

		BeforeEach(func() {
			stored = tenantWithName("immutable-sub")
			createForReal(stored)
		})

		It("is immutable", func() {
			patch := []byte(`{"spec":{"subdomain":"other"}}`)
			err := k8sClient.Patch(ctx, stored.DeepCopy(), client.RawPatch(types.MergePatchType, patch))
			Expect(apierrors.IsInvalid(err)).To(BeTrue(), "expected an Invalid error, got: %v", err)
			Expect(err.Error()).To(ContainSubstring("spec.subdomain: Invalid value: \"other\": subdomain is immutable"))

			got := &tlmv1alpha1.Tenant{}
			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: "immutable-sub"}, got)).To(Succeed())
			Expect(got.Spec.Subdomain).To(Equal("case"))
			Expect(got.Generation).To(Equal(int64(1)))
		})

		It("accepts a patch that sets the same value", func() {
			patch := []byte(`{"spec":{"subdomain":"case","displayName":"Renamed"}}`)
			Expect(k8sClient.Patch(ctx, stored.DeepCopy(), client.RawPatch(types.MergePatchType, patch))).To(Succeed())
		})
	})
})
