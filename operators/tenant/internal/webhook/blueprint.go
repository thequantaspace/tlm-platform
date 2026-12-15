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

package webhook

import (
	"context"

	admissionv1 "k8s.io/api/admission/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	tlmadmission "github.com/thequantaspace/tlm-platform/operators/tenant/internal/admission"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
)

// BlueprintValidator validates ServiceBlueprints. It never looks at Tenants, so a catalog change
// that breaks a Tenant is accepted, and the reconciler reports it.
type BlueprintValidator struct {
	Reader client.Reader
	Plans  config.Plans
}

var _ admission.Validator[*tlmv1alpha1.ServiceBlueprint] = &BlueprintValidator{}

// ValidateCreate runs every ServiceBlueprint rule.
func (v *BlueprintValidator) ValidateCreate(ctx context.Context, bp *tlmv1alpha1.ServiceBlueprint) (admission.Warnings, error) {
	return v.validate(ctx, bp, admissionv1.Create)
}

// ValidateUpdate runs the same rules as ValidateCreate, without ratcheting.
func (v *BlueprintValidator) ValidateUpdate(ctx context.Context, _, bp *tlmv1alpha1.ServiceBlueprint) (admission.Warnings, error) {
	return v.validate(ctx, bp, admissionv1.Update)
}

// ValidateDelete is never called: the webhook configuration doesn't register DELETE.
func (v *BlueprintValidator) ValidateDelete(context.Context, *tlmv1alpha1.ServiceBlueprint) (admission.Warnings, error) {
	return nil, nil
}

func (v *BlueprintValidator) validate(ctx context.Context, bp *tlmv1alpha1.ServiceBlueprint, op admissionv1.Operation) (admission.Warnings, error) {
	cat, err := catalog(ctx, v.Reader)
	if err != nil {
		return nil, answer(ctx, kindBlueprint, bp.Name, op, nil, err)
	}
	vs, warnings := tlmadmission.ValidateBlueprint(bp, v.Plans, cat)
	return warnings, answer(ctx, kindBlueprint, bp.Name, op, vs, nil)
}
