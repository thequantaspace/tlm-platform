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
	"errors"
	"testing"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// failingReader fails every List of the kinds in fail, so a cache that can't answer gives an
// internal error and never a decision from an empty catalog.
type failingReader struct {
	client.Reader
	fail map[string]bool
}

func (r failingReader) List(ctx context.Context, list client.ObjectList, opts ...client.ListOption) error {
	switch list.(type) {
	case *tlmv1alpha1.ServiceBlueprintList:
		if r.fail["blueprints"] {
			return errors.New("cache not synced")
		}
	case *tlmv1alpha1.TenantList:
		if r.fail["tenants"] {
			return errors.New("cache not synced")
		}
	}
	return r.Reader.List(ctx, list, opts...)
}

func TestValidatorsFailClosedWhenTheCacheCantAnswer(t *testing.T) {
	s := runtime.NewScheme()
	if err := tlmv1alpha1.AddToScheme(s); err != nil {
		t.Fatal(err)
	}
	base := fake.NewClientBuilder().WithScheme(s).
		WithIndex(&tlmv1alpha1.Tenant{}, "spec.subdomain", func(o client.Object) []string {
			return []string{o.(*tlmv1alpha1.Tenant).Spec.Subdomain}
		}).Build()
	tn := &tlmv1alpha1.Tenant{}
	tn.Name, tn.Spec.Subdomain, tn.Spec.Admin.Email = nAcme, nAcme, "admin@example.com"
	bp := &tlmv1alpha1.ServiceBlueprint{}
	bp.Name = nWidget
	ctx := context.Background()

	for name, fail := range map[string]map[string]bool{
		"catalog": {"blueprints": true},
		"tenants": {"tenants": true},
	} {
		t.Run(name, func(t *testing.T) {
			reader := failingReader{Reader: base, fail: fail}
			tv := &TenantValidator{Reader: reader}
			if _, err := tv.ValidateCreate(ctx, tn); !apierrors.IsInternalError(err) {
				t.Errorf("Tenant create: got %v, want an internal error", err)
			}
			_, err := tv.ValidateUpdate(ctx, tn, tn)
			if wantErr := fail["blueprints"]; wantErr != apierrors.IsInternalError(err) {
				t.Errorf("Tenant update: got %v", err)
			}
			_, err = (&BlueprintValidator{Reader: reader}).ValidateCreate(ctx, bp)
			if wantErr := fail["blueprints"]; wantErr != apierrors.IsInternalError(err) {
				t.Errorf("blueprint create: got %v", err)
			}
		})
	}
}

func TestValidateDeleteIsANoOp(t *testing.T) {
	ctx := context.Background()
	if w, err := (&TenantValidator{}).ValidateDelete(ctx, &tlmv1alpha1.Tenant{}); w != nil || err != nil {
		t.Errorf("Tenant ValidateDelete = %v, %v", w, err)
	}
	if w, err := (&BlueprintValidator{}).ValidateDelete(ctx, &tlmv1alpha1.ServiceBlueprint{}); w != nil || err != nil {
		t.Errorf("ServiceBlueprint ValidateDelete = %v, %v", w, err)
	}
}
