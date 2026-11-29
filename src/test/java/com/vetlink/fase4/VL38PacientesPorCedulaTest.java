package com.vetlink.fase4;

import com.vetlink.cita.model.EstadoCita;
import com.vetlink.historial.service.PacientesVeterinarioService;
import com.vetlink.mascota.model.Mascota;
import com.vetlink.support.PruebaWebBase;
import com.vetlink.usuario.model.Usuario;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;

import java.time.LocalDate;
import java.time.LocalTime;
import java.util.Collection;

import static org.assertj.core.api.Assertions.assertThat;
import static org.hamcrest.Matchers.containsString;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.content;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

/** VL-38: "Pacientes" (veterinario) y "Mascotas" (recepción) se buscan por la cédula del dueño, sin ampliar el alcance. */
class VL38PacientesPorCedulaTest extends PruebaWebBase {

    @Autowired PacientesVeterinarioService pacientesService;

    private Usuario duenioConCedula() {
        Usuario d = crearDuenio();
        d.setNumeroDocumento(String.valueOf(1_000_000_000L + siguiente()));
        return d;
    }

    private Mascota atendida(Usuario duenio, Usuario vet, com.vetlink.veterinaria.model.Veterinaria clinica, int hora) {
        Mascota m = crearMascota(duenio);
        crearCita(m, vet, clinica, LocalDate.now().plusDays(1), LocalTime.of(hora, 0), EstadoCita.CONFIRMADA);
        return m;
    }

    @SuppressWarnings("unchecked")
    private Collection<Integer> pacientes(Usuario vet, String cedula) throws Exception {
        var req = get("/historial/pacientes").with(como(vet));
        if (cedula != null) req = req.param("cedula", cedula);
        var model = mockMvc.perform(req).andExpect(status().isOk()).andReturn().getModelAndView().getModel();
        return ((Collection<Mascota>) model.get("pacientes")).stream().map(Mascota::getIdMascota).toList();
    }

    @Test
    void filtraPorCedulaDelDuenioSoloEntreSusPacientes() throws Exception {
        var clinica = crearClinica();
        var vet = crearVeterinario(clinica);
        var otroVet = crearVeterinario(clinica);
        var ana = duenioConCedula();
        var luis = duenioConCedula();
        var m1 = atendida(ana, vet, clinica, 9);
        var m2 = atendida(ana, vet, clinica, 10);
        var deLuis = atendida(luis, vet, clinica, 11);
        var anaConOtroVet = atendida(ana, otroVet, clinica, 12);
        sincronizar();

        // Sin cédula: todos sus pacientes (comportamiento anterior).
        assertThat(pacientes(vet, null)).containsExactlyInAnyOrder(m1.getIdMascota(), m2.getIdMascota(), deLuis.getIdMascota());
        // Con cédula: solo los de ese dueño y solo los que atiende este veterinario.
        assertThat(pacientes(vet, ana.getNumeroDocumento()))
                .containsExactlyInAnyOrder(m1.getIdMascota(), m2.getIdMascota())
                .doesNotContain(anaConOtroVet.getIdMascota());
        // El otro veterinario no ve las mascotas de Ana que no atiende.
        assertThat(pacientes(otroVet, ana.getNumeroDocumento())).containsExactly(anaConOtroVet.getIdMascota());
    }

    @Test
    void entradasVaciasOInvalidasNoRompenLaPagina() throws Exception {
        var clinica = crearClinica();
        var vet = crearVeterinario(clinica);
        var m = atendida(duenioConCedula(), vet, clinica, 9);
        sincronizar();

        assertThat(pacientes(vet, "")).containsExactly(m.getIdMascota());
        assertThat(pacientes(vet, "   ")).containsExactly(m.getIdMascota());
        for (String mala : new String[]{"abc", "12", "1234567890123456789", "1' or '1'='1", "<script>"}) {
            mockMvc.perform(get("/historial/pacientes").param("cedula", mala).with(como(vet)))
                    .andExpect(status().isOk())
                    .andExpect(content().string(containsString("La cédula debe tener solo números")));
        }
        mockMvc.perform(get("/historial/pacientes").param("cedula", "99999999").with(como(vet)))
                .andExpect(status().isOk())
                .andExpect(content().string(containsString("No hay pacientes tuyos cuyo dueño tenga la cédula 99999999")));
    }

    @Test
    void aceptaPuntosYEspaciosComoSeparadores() {
        var clinica = crearClinica();
        var vet = crearVeterinario(clinica);
        var duenio = crearDuenio();
        duenio.setNumeroDocumento("1012345678");
        var m = atendida(duenio, vet, clinica, 9);
        sincronizar();

        var r = pacientesService.buscar(vet.getIdUsuario(), " 1.012.345 678 ");
        assertThat(r.error()).isNull();
        assertThat(r.cedula()).isEqualTo("1012345678");
        assertThat(r.pacientes()).extracting(Mascota::getIdMascota).containsExactly(m.getIdMascota());
    }

    @SuppressWarnings("unchecked")
    private Collection<Integer> mascotasRecepcion(Usuario recepcion, String cedula) throws Exception {
        var req = get("/recepcion/mascotas").with(como(recepcion));
        if (cedula != null) req = req.param("cedula", cedula);
        var model = mockMvc.perform(req).andExpect(status().isOk()).andReturn().getModelAndView().getModel();
        return ((Collection<Mascota>) model.get("mascotas")).stream().map(Mascota::getIdMascota).toList();
    }

    @Test
    void recepcionBuscaPorCedulaSoloEnSuClinica() throws Exception {
        var clinica = crearClinica();
        var otraClinica = crearClinica();
        var vet = crearVeterinario(clinica);
        var vetOtra = crearVeterinario(otraClinica);
        var recepcion = crearRecepcionista(clinica, false);
        var recepcionOtra = crearRecepcionista(otraClinica, false);
        var ana = duenioConCedula();
        var luis = duenioConCedula();
        var m1 = atendida(ana, vet, clinica, 9);
        var deLuis = atendida(luis, vet, clinica, 10);
        var anaEnOtra = atendida(ana, vetOtra, otraClinica, 11);
        sincronizar();

        assertThat(mascotasRecepcion(recepcion, null)).containsExactlyInAnyOrder(m1.getIdMascota(), deLuis.getIdMascota());
        assertThat(mascotasRecepcion(recepcion, ana.getNumeroDocumento())).containsExactly(m1.getIdMascota());
        assertThat(mascotasRecepcion(recepcionOtra, ana.getNumeroDocumento())).containsExactly(anaEnOtra.getIdMascota());

        mockMvc.perform(get("/recepcion/mascotas").param("cedula", "abc").with(como(recepcion)))
                .andExpect(status().isOk())
                .andExpect(content().string(containsString("La cédula debe tener solo números")));
        mockMvc.perform(get("/recepcion/mascotas").param("cedula", "99999999").with(como(recepcion)))
                .andExpect(status().isOk())
                .andExpect(content().string(containsString("No hay mascotas en tu clínica cuyo dueño tenga la cédula 99999999")));
    }
}
