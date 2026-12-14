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
	"fmt"

	admissionv1 "k8s.io/api/admission/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	tlmadmission "github.com/thequantaspace/tlm-platform/operators/tenant/internal/admission"
)

// TenantValidator validates Tenants against the cached catalog and the other Tenants.
type TenantValidator struct {
	Reader client.Reader
}

var _ admission.Validator[*tlmv1alpha1.Tenant] = &TenantValidator{}

// ValidateCreate runs every Tenant rule, subdomain uniqueness included.
func (v *TenantValidator) ValidateCreate(ctx context.Context, t *tlmv1alpha1.Tenant) (admission.Warnings, error) {
	vs, err := v.validateCreate(ctx, t)
	return nil, answer(ctx, kindTenant, t.Name, admissionv1.Create, vs, err)
}

func (v *TenantValidator) validateCreate(ctx context.Context, t *tlmv1alpha1.Tenant) (tlmadmission.Violations, error) {
	cat, err := catalog(ctx, v.Reader)
	if err != nil {
		return nil, err
	}
	claimants := &tlmv1alpha1.TenantList{}
	if err := v.Reader.List(ctx, claimants, client.MatchingFields{tlmadmission.SubdomainIndex: t.Spec.Subdomain}); err != nil {
		return nil, apierrors.NewInternalError(fmt.Errorf("listing Tenants by subdomain: %w", err))
	}
	vs := tlmadmission.ValidateTenant(t, cat)
	return append(vs, tlmadmission.SubdomainUnique(t, claimants.Items)...), nil
}

// ValidateUpdate denies only violations the old object didn't already have (ratcheting), and lets
// a Tenant that is being deleted through. Uniqueness isn't checked: the subdomain is immutable.
func (v *TenantValidator) ValidateUpdate(ctx context.Context, oldT, newT *tlmv1alpha1.Tenant) (admission.Warnings, error) {
	if !newT.DeletionTimestamp.IsZero() {
		return nil, answer(ctx, kindTenant, newT.Name, admissionv1.Update, nil, nil)
	}
	cat, err := catalog(ctx, v.Reader)
	if err != nil {
		return nil, answer(ctx, kindTenant, newT.Name, admissionv1.Update, nil, err)
	}
	vs := tlmadmission.Ratchet(tlmadmission.ValidateTenant(newT, cat), tlmadmission.ValidateTenant(oldT, cat))
	vs = append(vs, tlmadmission.AdminFrozen(oldT, newT)...)
	return nil, answer(ctx, kindTenant, newT.Name, admissionv1.Update, vs, nil)
}

// ValidateDelete is never called: the webhook configuration doesn't register DELETE.
func (v *TenantValidator) ValidateDelete(context.Context, *tlmv1alpha1.Tenant) (admission.Warnings, error) {
	return nil, nil
}
