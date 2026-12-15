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

package admission

import (
	"slices"
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const setupPathMessage = `spec.onboarding.provisionAdmin.setupPath: Invalid value: "/start": must be one of this blueprint's ` +
	`Exact ingress paths, because the setup link goes through the tenant route`

// withSetupPath declares a provisionAdmin hook whose setupPath is /start.
func withSetupPath(bp *tlmv1alpha1.ServiceBlueprint) {
	bp.Spec.Onboarding = &tlmv1alpha1.Onboarding{ProvisionAdmin: &tlmv1alpha1.ProvisionAdminHook{
		Hook: tlmv1alpha1.Hook{Path: "/hook/provision", ServicePort: 8443}, SetupPath: "/start",
	}}
}

const (
	frozenTenant = "acme"
	frozenEmail  = "admin@example.com"
	otherEmail   = "other@example.com"
)

func TestSetupPathRule(t *testing.T) {
	tests := []struct {
		name string
		bp   *tlmv1alpha1.ServiceBlueprint
		want []string
	}{
		{"no onboarding", widgetBP(), nil},
		{"onboarding without provisionAdmin", widgetBP(func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.Onboarding = &tlmv1alpha1.Onboarding{InviteAdmin: &tlmv1alpha1.Hook{Path: "/hook/invite", ServicePort: 8443}}
		}), nil},
		{"setupPath is an Exact path", widgetBP(withSetupPath,
			ingress(path("/other", tlmv1alpha1.IngressPathTypeExact), path("/start", tlmv1alpha1.IngressPathTypeExact))), nil},
		{"setupPath is only a PathPrefix", widgetBP(withSetupPath,
			ingress(path("/start", tlmv1alpha1.IngressPathTypePathPrefix))), []string{setupPathMessage}},
		{"setupPath is not routed", widgetBP(withSetupPath,
			ingress(path("/started", tlmv1alpha1.IngressPathTypeExact))), []string{setupPathMessage}},
		{"no ingress at all", widgetBP(withSetupPath), []string{setupPathMessage}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			vs, _ := ValidateBlueprint(tc.bp, testPlans, nil)
			var got []string
			for _, v := range vs {
				got = append(got, v.Err.Error())
				if v.Rule != RuleBlueprintSetupPath {
					t.Errorf("rule %s, want %s", v.Rule, RuleBlueprintSetupPath)
				}
			}
			if !slices.Equal(got, tc.want) {
				t.Errorf("errors:\n got  %q\n want %q", got, tc.want)
			}
		})
	}
}

func TestAdminFrozen(t *testing.T) {
	const frozen = "spec.admin: Forbidden: the admin was provisioned from these values and can't change; " +
		"contact the tenant's admin to change their profile"
	admin := tlmv1alpha1.TenantAdmin{FirstName: "Jane", LastName: "Doe", Email: frozenEmail}
	tenant := func(a tlmv1alpha1.TenantAdmin, provisioned bool) *tlmv1alpha1.Tenant {
		return &tlmv1alpha1.Tenant{
			ObjectMeta: metav1.ObjectMeta{Name: frozenTenant},
			Spec:       tlmv1alpha1.TenantSpec{Admin: a, DisplayName: "Acme"},
			Status:     tlmv1alpha1.TenantStatus{AdminProvisioned: provisioned},
		}
	}
	changed := func(mut func(*tlmv1alpha1.TenantAdmin)) tlmv1alpha1.TenantAdmin {
		a := admin
		mut(&a)
		return a
	}
	tests := []struct {
		name       string
		old, new   *tlmv1alpha1.Tenant
		wantDenied bool
	}{
		{"not provisioned: email may change", tenant(admin, false),
			tenant(changed(func(a *tlmv1alpha1.TenantAdmin) { a.Email = otherEmail }), false), false},
		{"provisioned: unchanged admin", tenant(admin, true), tenant(admin, true), false},
		{"provisioned: other spec fields may change", tenant(admin, true),
			func() *tlmv1alpha1.Tenant { t := tenant(admin, true); t.Spec.DisplayName = "Renamed"; return t }(), false},
		{"provisioned: email", tenant(admin, true),
			tenant(changed(func(a *tlmv1alpha1.TenantAdmin) { a.Email = otherEmail }), true), true},
		{"provisioned: first name", tenant(admin, true),
			tenant(changed(func(a *tlmv1alpha1.TenantAdmin) { a.FirstName = "Other" }), true), true},
		{"provisioned: last name", tenant(admin, true),
			tenant(changed(func(a *tlmv1alpha1.TenantAdmin) { a.LastName = "Other" }), true), true},
		// Only the stored status counts: a request can't unfreeze by claiming adminProvisioned=false.
		{"provisioned in the old object only", tenant(admin, true),
			tenant(changed(func(a *tlmv1alpha1.TenantAdmin) { a.Email = otherEmail }), false), true},
		{"provisioned in the new object only", tenant(admin, false),
			tenant(changed(func(a *tlmv1alpha1.TenantAdmin) { a.Email = otherEmail }), true), false},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			vs := AdminFrozen(tc.old, tc.new)
			if !tc.wantDenied {
				if len(vs) != 0 {
					t.Fatalf("denied: %v", vs.Errors())
				}
				return
			}
			if len(vs) != 1 || vs[0].Rule != RuleTenantAdminFrozen || vs[0].Err.Error() != frozen {
				t.Fatalf("got %v, want one %s violation %q", vs, RuleTenantAdminFrozen, frozen)
			}
			// The denial names no value from spec.admin.
			for _, v := range []string{admin.Email, otherEmail, admin.FirstName, admin.LastName} {
				if strings.Contains(strings.ToLower(vs[0].Err.Error()), strings.ToLower(v)) {
					t.Errorf("denial mentions %q", v)
				}
			}
		})
	}
}

func TestReservedNames(t *testing.T) {
	named := func(n string) bpOpt {
		return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Name = n }
	}
	secret := func(n string) bpOpt {
		return func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.GeneratedSecrets = append(bp.Spec.GeneratedSecrets, tlmv1alpha1.GeneratedSecret{Name: n, Key: "k"})
		}
	}
	tests := []struct {
		name string
		bp   *tlmv1alpha1.ServiceBlueprint
		want []string
	}{
		{"ordinary name", widgetBP(named("widget")), nil},
		{"tlm- prefix", widgetBP(named("tlm-tenant-operator")), []string{RuleBlueprintReservedName}},
		{"bare tlm prefix", widgetBP(named("tlm-x")), []string{RuleBlueprintReservedName}},
		{"default ServiceAccount", widgetBP(named("default")), []string{RuleBlueprintReservedName}},
		{"collector Service", widgetBP(named("otel-collector")), []string{RuleBlueprintReservedName}},
		{"tlm inside the name", widgetBP(named("widget-tlm")), nil},
		{"ordinary Secret", widgetBP(secret("signing-key")), nil},
		{"Secret ending in -tls", widgetBP(secret("widget-tls")), []string{RuleBlueprintGeneratedSecret}},
		{"Secret starting with tlm-", widgetBP(secret("tlm-key")), []string{RuleBlueprintGeneratedSecret}},
		{"tls inside a Secret name", widgetBP(secret("tls-key")), nil},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			vs, _ := ValidateBlueprint(tc.bp, testPlans, nil)
			var got []string
			for _, v := range vs {
				got = append(got, v.Rule)
				if want := map[string]string{RuleBlueprintReservedName: "reserved", RuleBlueprintGeneratedSecret: "-tls"}[v.Rule]; !strings.Contains(v.Err.Error(), want) {
					t.Errorf("%s message %q lacks %q", v.Rule, v.Err.Error(), want)
				}
			}
			if !slices.Equal(got, tc.want) {
				t.Errorf("rules: got %q, want %q", got, tc.want)
			}
		})
	}
}
