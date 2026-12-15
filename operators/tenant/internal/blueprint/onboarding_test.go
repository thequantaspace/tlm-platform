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

package blueprint

import (
	"errors"
	"testing"

	. "github.com/onsi/gomega"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	setupStart = "/start"
	bpWidget   = "widget"
	bpGadget   = "gadget"
	bpGizmo    = "gizmo"
)

func onboardingBP(name string, o *tlmv1alpha1.Onboarding, egress ...tlmv1alpha1.PlatformEndpoint) *tlmv1alpha1.ServiceBlueprint {
	return &tlmv1alpha1.ServiceBlueprint{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Spec:       tlmv1alpha1.ServiceBlueprintSpec{Onboarding: o, PlatformEgress: egress},
	}
}

func hook(path string, port int32) *tlmv1alpha1.Hook {
	return &tlmv1alpha1.Hook{Path: path, ServicePort: port}
}

func provision(port int32) *tlmv1alpha1.ProvisionAdminHook {
	return &tlmv1alpha1.ProvisionAdminHook{Hook: *hook("/hook/provision", port), SetupPath: setupStart, Fields: map[string]string{tierKey: gold}}
}

func catalogOf(bps ...*tlmv1alpha1.ServiceBlueprint) map[string]*tlmv1alpha1.ServiceBlueprint {
	out := map[string]*tlmv1alpha1.ServiceBlueprint{}
	for _, bp := range bps {
		out[bp.Name] = bp
	}
	return out
}

func TestResolveHooks(t *testing.T) {
	split := catalogOf(
		onboardingBP(bpWidget, &tlmv1alpha1.Onboarding{ProvisionAdmin: provision(8443), AdminStatus: hook("/hook/status", 8443)}),
		onboardingBP(bpGadget, &tlmv1alpha1.Onboarding{InviteAdmin: hook("/hook/invite", 9443)}),
		onboardingBP(bpGizmo, nil),
	)
	cases := []struct {
		name       string
		catalog    map[string]*tlmv1alpha1.ServiceBlueprint
		applicable []string
		want       Hooks
		conflict   *HookConflictError
	}{
		{name: "none", catalog: split, applicable: []string{bpGizmo}},
		{name: "one blueprint with every hook", applicable: []string{bpWidget},
			catalog: catalogOf(onboardingBP(bpWidget, &tlmv1alpha1.Onboarding{
				ProvisionAdmin: provision(8443), InviteAdmin: hook("/hook/invite", 8443), AdminStatus: hook("/hook/status", 8443)})),
			want: Hooks{
				Provision: &ProvisionTarget{HookTarget: HookTarget{bpWidget, *hook("/hook/provision", 8443)}, SetupPath: setupStart, Fields: map[string]string{tierKey: gold}},
				Invite:    &HookTarget{bpWidget, *hook("/hook/invite", 8443)},
				Status:    &HookTarget{bpWidget, *hook("/hook/status", 8443)},
			}},
		{name: "hooks split across blueprints", catalog: split, applicable: []string{bpGadget, bpGizmo, bpWidget},
			want: Hooks{
				Provision: &ProvisionTarget{HookTarget: HookTarget{bpWidget, *hook("/hook/provision", 8443)}, SetupPath: setupStart, Fields: map[string]string{tierKey: gold}},
				Invite:    &HookTarget{bpGadget, *hook("/hook/invite", 9443)},
				Status:    &HookTarget{bpWidget, *hook("/hook/status", 8443)},
			}},
		{name: "a hook on a blueprint that doesn't apply is ignored", catalog: split, applicable: []string{bpWidget},
			want: Hooks{
				Provision: &ProvisionTarget{HookTarget: HookTarget{bpWidget, *hook("/hook/provision", 8443)}, SetupPath: setupStart, Fields: map[string]string{tierKey: gold}},
				Status:    &HookTarget{bpWidget, *hook("/hook/status", 8443)},
			}},
		{name: "conflict names both blueprints", applicable: []string{bpGadget, bpWidget},
			catalog: catalogOf(
				onboardingBP(bpWidget, &tlmv1alpha1.Onboarding{InviteAdmin: hook("/hook/invite", 8443)}),
				onboardingBP(bpGadget, &tlmv1alpha1.Onboarding{InviteAdmin: hook("/hook/invite", 8443)})),
			conflict: &HookConflictError{Hook: HookInviteAdmin, Blueprints: [2]string{bpGadget, bpWidget}}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			g := NewWithT(t)
			got, err := ResolveHooks(tc.catalog, tc.applicable)
			if tc.conflict != nil {
				var ce *HookConflictError
				g.Expect(errors.As(err, &ce)).To(BeTrue())
				g.Expect(ce).To(Equal(tc.conflict))
				g.Expect(err.Error()).To(Equal("blueprints gadget and widget both declare the inviteAdmin hook"))
				return
			}
			g.Expect(err).NotTo(HaveOccurred())
			g.Expect(got).To(Equal(tc.want))
		})
	}
}

func TestHookPortsAndMailEgress(t *testing.T) {
	g := NewWithT(t)
	cat := catalogOf(
		onboardingBP(bpWidget, &tlmv1alpha1.Onboarding{ProvisionAdmin: provision(9443), AdminStatus: hook("/hook/status", 8443), InviteAdmin: hook("/x", 9443)}),
		onboardingBP(bpGadget, &tlmv1alpha1.Onboarding{InviteAdmin: hook("/hook/invite", 8443)}, tlmv1alpha1.PlatformEndpointMail),
		onboardingBP(bpGizmo, nil, tlmv1alpha1.PlatformEndpointMail),
		onboardingBP("doodad", nil),
	)
	all := []string{"doodad", bpGadget, bpGizmo, bpWidget}
	g.Expect(HookPorts(cat, all)).To(Equal(map[string][]int32{bpWidget: {8443, 9443}, bpGadget: {8443}}))
	g.Expect(HookPorts(cat, []string{"doodad"})).To(BeEmpty())
	g.Expect(MailEgress(cat, all)).To(Equal([]string{bpGadget, bpGizmo}))
	g.Expect(MailEgress(cat, []string{bpWidget})).To(BeEmpty())
}

func TestSecretOwners(t *testing.T) {
	g := NewWithT(t)
	withSecrets := func(name string, secrets ...string) *tlmv1alpha1.ServiceBlueprint {
		bp := onboardingBP(name, nil)
		for _, s := range secrets {
			bp.Spec.GeneratedSecrets = append(bp.Spec.GeneratedSecrets, tlmv1alpha1.GeneratedSecret{Name: s, Key: "KEY"})
		}
		return bp
	}
	cat := catalogOf(withSecrets(bpWidget, "signing", "shared"), withSecrets(bpGadget, "shared"), withSecrets(bpGizmo, "other"))
	g.Expect(SecretOwners(cat, []string{bpWidget, bpGadget})).To(Equal(map[string]string{"signing": bpWidget, "shared": bpGadget}))
	g.Expect(SecretOwners(cat, []string{bpWidget})).To(Equal(map[string]string{"signing": bpWidget, "shared": bpWidget}))
}

// TestContractOnboarding checks the app's real blueprints against the onboarding rules, without
// naming any of them: every contract Tenant resolves its hooks without a conflict, and wherever a
// provisionAdmin hook applies, its setupPath is an Exact ingress path of the same blueprint.
func TestContractOnboarding(t *testing.T) {
	g := NewWithT(t)
	catalog, _, tenants := loadContract(t)
	g.Expect(tenants).NotTo(BeEmpty())
	provisioned := 0
	for name, tenant := range tenants {
		hooks, err := ResolveHooks(catalog, Resolve(catalog, tenant).Applicable)
		g.Expect(err).NotTo(HaveOccurred(), "tenant %s", name)
		if hooks.Provision == nil {
			continue
		}
		provisioned++
		var exact bool
		for _, in := range catalog[hooks.Provision.Blueprint].Spec.Ingress {
			exact = exact || in.PathType == tlmv1alpha1.IngressPathTypeExact && in.Path == hooks.Provision.SetupPath
		}
		g.Expect(exact).To(BeTrue(), "tenant %s: setupPath %s", name, hooks.Provision.SetupPath)
	}
	g.Expect(provisioned).To(BeNumerically(">", 0), "the contract declares a provisionAdmin hook")
	for _, bp := range catalog {
		for _, s := range bp.Spec.GeneratedSecrets {
			g.Expect(s.Name).NotTo(HavePrefix("tlm-"), bp.Name)
		}
	}
}
