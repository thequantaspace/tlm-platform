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
	"fmt"
	"slices"
	"strings"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// blueprintOnboarding is a blueprint that uses every milestone 8 field.
const blueprintOnboarding = `
apiVersion: tlm.quantaspace.com/v1alpha1
kind: ServiceBlueprint
metadata:
  name: widget
spec:
  target:
    apiVersion: apps.example.com/v1alpha1
    kind: EchoService
  eligibility:
    plans: [free]
  defaultEnablement: optIn
  readiness:
    condition: Ready
  ingress:
    - path: /start
      pathType: Exact
      servicePort: 8443
  onboarding:
    provisionAdmin:
      path: /hook/provision
      servicePort: 8443
      setupPath: /start
      fields:
        role: owner
    inviteAdmin:
      path: /hook/invite
      servicePort: 8443
    adminStatus:
      path: /hook/status
      servicePort: 9443
  generatedSecrets:
    - name: signing-key
      key: SIGNING_KEY
  platformEgress: [mail]
`

func hook(path string, port int64) map[string]any {
	return map[string]any{"path": path, "servicePort": port}
}

func generatedSecret(name, key string) map[string]any {
	return map[string]any{"name": name, "key": key}
}

// manyFields returns n distinct, allowed provisionAdmin field names.
func manyFields(n int) map[string]any {
	fields := map[string]any{}
	for i := range n {
		fields[fmt.Sprintf("extra%d", i)] = "value"
	}
	return fields
}

// manySecrets returns n generated Secrets with distinct names.
func manySecrets(n int) []any {
	secrets := make([]any, 0, n)
	for i := range n {
		secrets = append(secrets, generatedSecret(fmt.Sprintf("key-%d", i), "VALUE"))
	}
	return secrets
}

const (
	keyOnboarding     = "onboarding"
	keyProvisionAdmin = "provisionAdmin"
)

// specPath returns a new slice spec.<parts>, so that no two mutations share a backing array.
func specPath(parts ...string) []string {
	return slices.Concat([]string{"spec"}, parts)
}

var (
	onboardingPath   = specPath(keyOnboarding)
	invitePath       = specPath(keyOnboarding, "inviteAdmin")
	provisionFields  = specPath(keyOnboarding, keyProvisionAdmin, "fields")
	generatedSecrets = specPath("generatedSecrets")
	platformEgress   = specPath("platformEgress")
)

var _ = Describe("ServiceBlueprint onboarding validation (milestone 8)", func() {
	It("accepts onboarding hooks, generated Secrets and platform egress together", func() {
		expectValid(blueprintFrom(blueprintOnboarding))
	})

	It("accepts a blueprint with only a generated Secret", func() {
		expectValid(blueprintFrom(blueprintOnboarding, remove(onboardingPath...), remove(platformEgress...)))
	})

	DescribeTable("rejects invalid onboarding fields and names the offending field",
		func(field string, m mutation) {
			expectInvalid(blueprintFrom(blueprintOnboarding, m), field)
		},
		Entry("hook path without a leading slash", "spec.onboarding.inviteAdmin.path",
			set(hook("hook/invite", 8443), invitePath...)),
		Entry("hook path with a query", "spec.onboarding.inviteAdmin.path",
			set(hook("/hook/invite?x=1", 8443), invitePath...)),
		Entry("hook path with a fragment", "spec.onboarding.inviteAdmin.path",
			set(hook("/hook/invite#top", 8443), invitePath...)),
		Entry("hook path longer than 256", "spec.onboarding.inviteAdmin.path",
			set(hook("/"+strings.Repeat("a", 256), 8443), invitePath...)),
		Entry("hook servicePort 0", "spec.onboarding.inviteAdmin.servicePort",
			set(hook("/hook/invite", 0), invitePath...)),
		Entry("hook servicePort 70000", "spec.onboarding.inviteAdmin.servicePort",
			set(hook("/hook/invite", 70000), invitePath...)),
		Entry("provisionAdmin path with a query", "spec.onboarding.provisionAdmin.path",
			set("/hook/provision?x", specPath(keyOnboarding, keyProvisionAdmin, "path")...)),
		Entry("empty onboarding", "spec.onboarding",
			set(map[string]any{}, onboardingPath...)),
		Entry("provisionAdmin without setupPath", "spec.onboarding.provisionAdmin.setupPath",
			remove(specPath(keyOnboarding, keyProvisionAdmin, "setupPath")...)),
		Entry("setupPath without a leading slash", "spec.onboarding.provisionAdmin.setupPath",
			set("start", specPath(keyOnboarding, keyProvisionAdmin, "setupPath")...)),
		Entry("more than 16 fields", "spec.onboarding.provisionAdmin.fields",
			set(manyFields(17), provisionFields...)),
		Entry("generated Secret name starting with tlm-", "spec.generatedSecrets[0].name",
			set([]any{generatedSecret("tlm-signing-key", "SIGNING_KEY")}, generatedSecrets...)),
		Entry("uppercase generated Secret name", "spec.generatedSecrets[0].name",
			set([]any{generatedSecret("Signing-Key", "SIGNING_KEY")}, generatedSecrets...)),
		Entry("generated Secret key with a slash", "spec.generatedSecrets[0].key",
			set([]any{generatedSecret("signing-key", "SIGNING/KEY")}, generatedSecrets...)),
		Entry("generated Secret key with a space", "spec.generatedSecrets[0].key",
			set([]any{generatedSecret("signing-key", "SIGNING KEY")}, generatedSecrets...)),
		Entry("duplicate generated Secret names", "spec.generatedSecrets[1]",
			set([]any{generatedSecret("signing-key", "A"), generatedSecret("signing-key", "B")}, generatedSecrets...)),
		Entry("9 generated Secrets", "spec.generatedSecrets",
			set(manySecrets(9), generatedSecrets...)),
		Entry("unknown platform endpoint", "spec.platformEgress[0]",
			set([]any{"smtp"}, platformEgress...)),
		Entry("duplicate platform endpoint", "spec.platformEgress[1]",
			set([]any{"mail", "mail"}, platformEgress...)),
	)

	It("accepts exactly 16 fields and 8 generated Secrets", func() {
		expectValid(blueprintFrom(blueprintOnboarding,
			set(manyFields(16), provisionFields...),
			set(manySecrets(8), generatedSecrets...)))
	})

	DescribeTable("rejects provisionAdmin fields that override TLM's request fields",
		func(key string) {
			obj := blueprintFrom(blueprintOnboarding, set(map[string]any{key: "x"}, provisionFields...))
			expectInvalid(obj, "spec.onboarding.provisionAdmin.fields")
			err := k8sClient.Create(ctx, obj, client.DryRunAll)
			Expect(err.Error()).To(ContainSubstring("fields may not override TLM's request fields"))
		},
		Entry("firstName", "firstName"),
		Entry("lastName", "lastName"),
		Entry("email", "email"),
		Entry("reissueSetupToken", "reissueSetupToken"),
	)
})

var _ = Describe("Tenant status.inviteResendHandled (milestone 8)", func() {
	DescribeTable("checks the length on a status update",
		func(length int, valid bool) {
			name := fmt.Sprintf("resend-%d", length)
			createForReal(tenantWithName(name))

			obj := &unstructured.Unstructured{}
			obj.SetGroupVersionKind(tlmv1alpha1.GroupVersion.WithKind("Tenant"))
			Expect(k8sClient.Get(ctx, client.ObjectKey{Name: name}, obj)).To(Succeed())
			Expect(unstructured.SetNestedField(obj.Object, strings.Repeat("r", length),
				"status", "inviteResendHandled")).To(Succeed())

			err := k8sClient.Status().Update(ctx, obj)
			if valid {
				Expect(err).NotTo(HaveOccurred())
				return
			}
			Expect(apierrors.IsInvalid(err)).To(BeTrue(), "expected an Invalid error, got: %v", err)
			Expect(err.Error()).To(ContainSubstring("status.inviteResendHandled"))
		},
		Entry("253 characters are accepted", 253, true),
		Entry("254 characters are rejected", 254, false),
	)
})

var _ = Describe("Reserved names (milestone 8, B1)", func() {
	DescribeTable("rejects a reserved blueprint name, with a message saying so",
		func(name string) {
			obj := blueprintFrom(blueprintOnboarding, set(name, "metadata", "name"))
			expectInvalid(obj, "reserved")
		},
		Entry("the tenant operator's name", "tlm-tenant-operator"),
		Entry("any tlm- name", "tlm-widget"),
		Entry("the built-in ServiceAccount", "default"),
		Entry("the platform collector Service", "otel-collector"),
	)

	DescribeTable("accepts names that only resemble a reserved one",
		func(name string) { expectValid(blueprintFrom(blueprintOnboarding, set(name, "metadata", "name"))) },
		Entry("tlm inside", "widget-tlm"),
		Entry("default as a prefix", "defaults"),
		Entry("collector alone", "collector"),
	)

	It("rejects a generated Secret name ending in -tls, with a message saying so", func() {
		obj := blueprintFrom(blueprintOnboarding, set([]any{generatedSecret("widget-tls", "KEY")}, generatedSecrets...))
		expectInvalid(obj, "spec.generatedSecrets[0].name")
		Expect(k8sClient.Create(ctx, obj, client.DryRunAll).Error()).To(ContainSubstring("-tls"))
	})

	It("accepts a generated Secret name with tls elsewhere", func() {
		expectValid(blueprintFrom(blueprintOnboarding, set([]any{generatedSecret("tls-key", "KEY")}, generatedSecrets...)))
	})
})

var _ = Describe("Tenant spec.admin freeze without a webhook (milestone 8, S2)", func() {
	const frozen = "spec.admin can't change once status.adminProvisioned is true"
	setProvisioned := func(name string, provisioned bool) {
		GinkgoHelper()
		obj := &unstructured.Unstructured{}
		obj.SetGroupVersionKind(tlmv1alpha1.GroupVersion.WithKind("Tenant"))
		Expect(k8sClient.Get(ctx, client.ObjectKey{Name: name}, obj)).To(Succeed())
		Expect(unstructured.SetNestedField(obj.Object, provisioned, "status", "adminProvisioned")).To(Succeed())
		Expect(k8sClient.Status().Update(ctx, obj)).To(Succeed())
	}
	changeAdmin := func(name, field, value string) error {
		obj := &unstructured.Unstructured{}
		obj.SetGroupVersionKind(tlmv1alpha1.GroupVersion.WithKind("Tenant"))
		Expect(k8sClient.Get(ctx, client.ObjectKey{Name: name}, obj)).To(Succeed())
		Expect(unstructured.SetNestedField(obj.Object, value, "spec", "admin", field)).To(Succeed())
		return k8sClient.Update(ctx, obj)
	}

	DescribeTable("denies a spec.admin change once provisioned, with no admission prefix",
		func(field, value string) {
			name := "frozen-" + strings.ToLower(field)
			createForReal(tenantWithName(name))
			setProvisioned(name, true)
			err := changeAdmin(name, field, value)
			Expect(apierrors.IsInvalid(err)).To(BeTrue(), "expected Invalid, got %v", err)
			Expect(err.Error()).To(ContainSubstring(frozen))
			Expect(err.Error()).NotTo(ContainSubstring("admission webhook"))
		},
		Entry("email", "email", "other@example.com"),
		Entry("firstName", "firstName", "Other"),
		Entry("lastName", "lastName", "Other"),
	)

	It("accepts the change before provisioning and after adminProvisioned is false", func() {
		createForReal(tenantWithName("not-frozen"))
		Expect(changeAdmin("not-frozen", "email", "other@example.com")).To(Succeed())
		setProvisioned("not-frozen", false)
		Expect(changeAdmin("not-frozen", "email", "third@example.com")).To(Succeed())
	})

	It("still accepts other spec changes and status writes once provisioned", func() {
		createForReal(tenantWithName("frozen-other"))
		setProvisioned("frozen-other", true)
		obj := &unstructured.Unstructured{}
		obj.SetGroupVersionKind(tlmv1alpha1.GroupVersion.WithKind("Tenant"))
		Expect(k8sClient.Get(ctx, client.ObjectKey{Name: "frozen-other"}, obj)).To(Succeed())
		Expect(unstructured.SetNestedField(obj.Object, "subscription", "spec", "plan")).To(Succeed())
		Expect(k8sClient.Update(ctx, obj)).To(Succeed())
		setProvisioned("frozen-other", true)
	})
})
