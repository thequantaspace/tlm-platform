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
	"fmt"
	"slices"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// Hook names, as they appear under spec.onboarding.
const (
	HookProvisionAdmin = "provisionAdmin"
	HookInviteAdmin    = "inviteAdmin"
	HookAdminStatus    = "adminStatus"
)

// HookTarget is one hook and the blueprint whose Service serves it.
type HookTarget struct {
	Blueprint string
	tlmv1alpha1.Hook
}

// ProvisionTarget is the provisionAdmin hook with its setup path and literal fields.
type ProvisionTarget struct {
	HookTarget
	SetupPath string
	Fields    map[string]string
}

// Hooks are the onboarding hooks of the blueprints that apply to one Tenant. A nil hook is
// declared by no applicable blueprint.
type Hooks struct {
	Provision *ProvisionTarget
	Invite    *HookTarget
	Status    *HookTarget
}

// HookConflictError says two applicable blueprints declare the same hook.
type HookConflictError struct {
	Hook       string
	Blueprints [2]string
}

func (e *HookConflictError) Error() string {
	return fmt.Sprintf("blueprints %s and %s both declare the %s hook", e.Blueprints[0], e.Blueprints[1], e.Hook)
}

// ResolveHooks collects the hooks of the applicable blueprints. applicable must be sorted, so the
// first conflict found is the same on every call.
func ResolveHooks(catalog map[string]*tlmv1alpha1.ServiceBlueprint, applicable []string) (Hooks, error) {
	var h Hooks
	owners := map[string]string{}
	claim := func(hook, bp string) error {
		if prev, ok := owners[hook]; ok {
			return &HookConflictError{Hook: hook, Blueprints: [2]string{prev, bp}}
		}
		owners[hook] = bp
		return nil
	}
	for _, name := range applicable {
		bp := catalog[name]
		if bp == nil || bp.Spec.Onboarding == nil {
			continue
		}
		o := bp.Spec.Onboarding
		if p := o.ProvisionAdmin; p != nil {
			if err := claim(HookProvisionAdmin, name); err != nil {
				return Hooks{}, err
			}
			h.Provision = &ProvisionTarget{HookTarget: HookTarget{Blueprint: name, Hook: p.Hook}, SetupPath: p.SetupPath, Fields: p.Fields}
		}
		if o.InviteAdmin != nil {
			if err := claim(HookInviteAdmin, name); err != nil {
				return Hooks{}, err
			}
			h.Invite = &HookTarget{Blueprint: name, Hook: *o.InviteAdmin}
		}
		if o.AdminStatus != nil {
			if err := claim(HookAdminStatus, name); err != nil {
				return Hooks{}, err
			}
			h.Status = &HookTarget{Blueprint: name, Hook: *o.AdminStatus}
		}
	}
	return h, nil
}

// HookPorts maps each applicable blueprint that declares a hook to the sorted set of its hook ports.
// It ignores conflicts: the tenant operator may reach every declared hook, and the onboarding
// controller refuses to call any while two blueprints claim the same one.
func HookPorts(catalog map[string]*tlmv1alpha1.ServiceBlueprint, applicable []string) map[string][]int32 {
	out := map[string][]int32{}
	for _, name := range applicable {
		bp := catalog[name]
		if bp == nil || bp.Spec.Onboarding == nil {
			continue
		}
		o := bp.Spec.Onboarding
		var ports []int32
		if o.ProvisionAdmin != nil {
			ports = append(ports, o.ProvisionAdmin.ServicePort)
		}
		for _, hk := range []*tlmv1alpha1.Hook{o.InviteAdmin, o.AdminStatus} {
			if hk != nil {
				ports = append(ports, hk.ServicePort)
			}
		}
		if len(ports) > 0 {
			slices.Sort(ports)
			out[name] = slices.Compact(ports)
		}
	}
	return out
}

// MailEgress lists, sorted, the applicable blueprints whose pods may reach the platform SMTP server.
func MailEgress(catalog map[string]*tlmv1alpha1.ServiceBlueprint, applicable []string) []string {
	var out []string
	for _, name := range applicable {
		if bp := catalog[name]; bp != nil && slices.Contains(bp.Spec.PlatformEgress, tlmv1alpha1.PlatformEndpointMail) {
			out = append(out, name)
		}
	}
	slices.Sort(out)
	return out
}

// SecretOwners maps each generated Secret name to the first applicable blueprint, by name, that
// declares it. A later blueprint that declares the same name doesn't own it.
func SecretOwners(catalog map[string]*tlmv1alpha1.ServiceBlueprint, applicable []string) map[string]string {
	out := map[string]string{}
	for _, name := range slices.Sorted(slices.Values(applicable)) {
		bp := catalog[name]
		if bp == nil {
			continue
		}
		for _, s := range bp.Spec.GeneratedSecrets {
			if _, taken := out[s.Name]; !taken {
				out[s.Name] = name
			}
		}
	}
	return out
}
