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

	"github.com/go-logr/logr"
	admissionv1 "k8s.io/api/admission/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/runtime/schema"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	logf "sigs.k8s.io/controller-runtime/pkg/log"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	tlmadmission "github.com/thequantaspace/tlm-platform/operators/tenant/internal/admission"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
)

const (
	kindTenant    = "Tenant"
	kindBlueprint = "ServiceBlueprint"
)

// Setup registers both validating webhooks with the manager. reader is the manager's cached
// client, and the cache must have the subdomain index (admission.IndexSubdomain).
func Setup(mgr ctrl.Manager, reader client.Reader, plans config.Plans) error {
	if err := ctrl.NewWebhookManagedBy(mgr, &tlmv1alpha1.Tenant{}).
		WithValidator(&TenantValidator{Reader: reader}).
		WithLogConstructor(logConstructor(kindTenant)).
		Complete(); err != nil {
		return fmt.Errorf("registering the Tenant webhook: %w", err)
	}
	if err := ctrl.NewWebhookManagedBy(mgr, &tlmv1alpha1.ServiceBlueprint{}).
		WithValidator(&BlueprintValidator{Reader: reader, Plans: plans}).
		WithLogConstructor(logConstructor(kindBlueprint)).
		Complete(); err != nil {
		return fmt.Errorf("registering the ServiceBlueprint webhook: %w", err)
	}
	return nil
}

// logConstructor gives every webhook log line the kind, name and operation, and tenant=<name> for
// Tenants. It leaves out the requesting user and the object, so no field value reaches the log.
func logConstructor(kind string) func(logr.Logger, *admission.Request) logr.Logger {
	return func(base logr.Logger, req *admission.Request) logr.Logger {
		log := base.WithValues("webhook", kind)
		if req == nil {
			return log
		}
		log = log.WithValues("kind", kind, "name", req.Name, "operation", req.Operation, "requestID", req.UID)
		if kind == kindTenant {
			log = log.WithValues("tenant", req.Name)
		}
		return log
	}
}

// catalog lists the registered blueprints. An error is an internal error, never an empty catalog,
// which would deny every feature key.
func catalog(ctx context.Context, reader client.Reader) (map[string]*tlmv1alpha1.ServiceBlueprint, error) {
	list := &tlmv1alpha1.ServiceBlueprintList{}
	if err := reader.List(ctx, list); err != nil {
		return nil, apierrors.NewInternalError(fmt.Errorf("reading the ServiceBlueprint catalog: %w", err))
	}
	out := make(map[string]*tlmv1alpha1.ServiceBlueprint, len(list.Items))
	for i := range list.Items {
		out[list.Items[i].Name] = &list.Items[i]
	}
	return out, nil
}

// answer counts and logs the outcome, and turns violations into one Invalid error with all of them.
func answer(ctx context.Context, kind, name string, op admissionv1.Operation, vs tlmadmission.Violations, err error) error {
	log := logf.FromContext(ctx)
	switch {
	case err != nil:
		admissionTotal.WithLabelValues(kind, string(op), "false").Inc()
		log.Error(err, "admission failed")
		return err
	case len(vs) == 0:
		admissionTotal.WithLabelValues(kind, string(op), "true").Inc()
		log.V(1).Info("allowed")
		return nil
	}
	admissionTotal.WithLabelValues(kind, string(op), "false").Inc()
	rules := vs.Rules()
	for _, r := range rules {
		denialsTotal.WithLabelValues(kind, r).Inc()
	}
	log.Info("denied", "reasons", rules, "violations", len(vs))
	return apierrors.NewInvalid(schema.GroupKind{Group: tlmv1alpha1.GroupVersion.Group, Kind: kind}, name, vs.Errors())
}
